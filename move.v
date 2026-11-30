module main

import math
import os
import elliotchance.vsql.vsql

struct MoveStats {
mut:
	into_index int    // chunk files moved into the index
	out        int    // chunks moved out of the index into files
	leftovers  int    // files removed because their chunk is in the index
	failed     int    // chunks that couldn't be read, so they weren't moved
	error      string // why the first of them failed
	stage      Stage = .missing_object
}

// skip records that sha couldn't be moved.
fn (mut m MoveStats) skip(sha string, err IError, log fn (string)) {
	log('skipped  chunk ${sha}: ${err.msg()}')
	m.failed++
	if m.error == '' {
		m.error = err.msg()
		if err is StageError {
			m.stage = err.stage
		}
	}
}

// move_batch is how many chunks are moved in one transaction.
const move_batch = 500

// move_chunks moves every chunk that's on the wrong side of small_chunks:
// a chunk file smaller than it into the index, and a chunk in the index that
// isn't smaller than it out to a file. The stored bytes are never compressed
// or decompressed again (so a change to no_compress never changes them),
// only the ZIP wrapper of a file is added or removed: ZIP in a file is DEFLATE
// in the index.
//
// Each move writes the new copy before removing the old one, so a crash can
// leave a chunk in both places, but never in neither. A file whose chunk is
// in the index is a leftover of that, and is removed first.
fn move_chunks(mut db vsql.Connection, config Config, log fn (string)) !MoveStats {
	mut result := MoveStats{}
	objects := known_objects(mut db)!

	for sha in object_files(config.dir) {
		if o := objects[sha] {
			if o.in_index {
				remove_object(config.dir, sha)
				result.leftovers++
			}
		}
	}

	mut into := []string{}
	mut out := []string{}
	for sha, o in objects {
		want := in_index(o.size, config.small_chunks)
		if want && !o.in_index {
			into << sha
		} else if !want && o.in_index {
			out << sha
		}
	}
	into.sort()
	out.sort()

	for start := 0; start < into.len; start += move_batch {
		batch := into[start..math.min(start + move_batch, into.len)]
		moved := move_into_index(mut db, config.dir, objects, batch, mut result, log) or {
			db.query('ROLLBACK') or {}
			return at(.write_index, err)
		}
		// Only once the rows are committed, so the chunk is never in
		// neither place.
		for sha in moved {
			remove_object(config.dir, sha)
		}
		result.into_index += moved.len
	}
	for start := 0; start < out.len; start += move_batch {
		batch := out[start..math.min(start + move_batch, out.len)]
		moved := move_out_of_index(mut db, config.dir, objects, batch, mut result, log) or {
			db.query('ROLLBACK') or {}
			return at(.write_index, err)
		}
		result.out += moved
	}

	if result.into_index > 0 || result.out > 0 {
		log('moved    ${result.into_index} chunks into the index, ${result.out} out of it')
	}
	if result.leftovers > 0 {
		log('removed  ${result.leftovers} chunk files that are also in the index')
	}
	if result.failed > 0 {
		return stage_error(result.stage, '${result.failed} chunks could not be moved (${result.error}), run amber fsck --hash')
	}
	return result
}

// move_into_index stores the chunk files of batch in the index and commits,
// returning the ones it moved. A chunk that can't be read, or doesn't match
// its SHA-256, is logged and left where it is.
fn move_into_index(mut db vsql.Connection, dir string, objects map[string]StoredObject, batch []string, mut result MoveStats, log fn (string)) ![]string {
	db.query('START TRANSACTION')!
	mut stmt := db.prepare('UPDATE objects SET data = ?, compression = ?, stored_size = ? WHERE sha256 = ?')!
	mut moved := []string{}
	for sha in batch {
		o := objects[sha]
		stored, compression := chunk_for_index(dir, sha, o) or {
			result.skip(sha, err, log)
			continue
		}
		stmt.query({
			'?1': vsql.new_binary_value(stored)
			'?2': vsql.new_varchar_value(compression)
			'?3': vsql.new_bigint_value(stored.len)
			'?4': vsql.new_varchar_value(sha)
		})!
		moved << sha
	}
	db.query('COMMIT')!
	return moved
}

// chunk_for_index reads a chunk file and checks it, and returns what to store
// in the index: the same bytes, without the ZIP wrapper.
fn chunk_for_index(dir string, sha string, o StoredObject) !([]u8, string) {
	path := object_path(dir, sha)
	if !os.is_file(path) {
		return stage_error(.missing_object, 'object ${sha} is missing')
	}
	stored := os.read_bytes(path) or { return at(.missing_object, err) }
	decode_object(sha, stored, o.compression, o.size)!
	if o.compression == 'ZIP' {
		return zip_to_deflate(stored) or { return at(.decompress, err) }, 'DEFLATE'
	}
	return stored, o.compression
}

// move_out_of_index writes the chunks of batch to files, then marks them as
// files in one transaction, returning how many it moved. A chunk that can't
// be read, or doesn't match its SHA-256, is logged and left where it is.
fn move_out_of_index(mut db vsql.Connection, dir string, objects map[string]StoredObject, batch []string, mut result MoveStats, log fn (string)) !int {
	mut written := map[string]StoredObject{}
	for sha in batch {
		o := objects[sha]
		stored := index_data(mut db, sha) or {
			result.skip(sha, at(.missing_object, err), log)
			continue
		}
		data := decode_object(sha, stored, o.compression, o.size) or {
			result.skip(sha, err, log)
			continue
		}
		file, compression := if o.compression == 'DEFLATE' {
			zip_single_entry(sha, data, stored), 'ZIP'
		} else {
			stored, o.compression
		}
		write_object(dir, sha, file)!
		written[sha] = StoredObject{
			stored_size: file.len
			compression: compression
		}
	}

	db.query('START TRANSACTION')!
	mut stmt := db.prepare('UPDATE objects SET data = NULL, compression = ?, stored_size = ? WHERE sha256 = ?')!
	for sha, o in written {
		stmt.query({
			'?1': vsql.new_varchar_value(o.compression)
			'?2': vsql.new_bigint_value(o.stored_size)
			'?3': vsql.new_varchar_value(sha)
		})!
	}
	db.query('COMMIT')!
	return written.len
}

// object_files returns the name (SHA-256) of every chunk file in the backup
// folder.
fn object_files(dir string) []string {
	mut result := []string{}
	for ab in os.ls(dir) or { [] } {
		if ab.len != 2 || !os.is_dir(os.join_path(dir, ab)) {
			continue
		}
		for cd in os.ls(os.join_path(dir, ab)) or { [] } {
			for name in os.ls(os.join_path(dir, ab, cd)) or { [] } {
				if name.len == 64 && name.starts_with(ab + cd) {
					result << name
				}
			}
		}
	}
	return result
}

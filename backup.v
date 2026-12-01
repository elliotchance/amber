module main

import crypto.sha256
import elliotchance.vsql.vsql

struct BackupStats {
mut:
	new       int
	changed   int
	moved     int // new paths with the same contents as a path that's gone
	unchanged int
	deleted   int
	skipped   int
	pruned    int // old versions removed by max_versions or max_size
	excluded  int // backed up paths that the patterns no longer include
}

// backup backs up every included file into the backup folder dir. now is the time
// (microseconds since the UNIX epoch) recorded as backed_up for every version
// added in this run.
fn backup(b Backup, now i64, log fn (string)) !BackupStats {
	dir := b.dir
	mut db := open_database(b)!
	defer {
		db.close()
	}

	config := read_config(mut db, dir)!
	mut result := BackupStats{}
	result.pruned += prune(mut db, config, now, log)!.versions
	latest := latest_versions(mut db, '', now)!
	mut objects := known_objects(mut db)!
	mut manifests := known_manifests(mut db)!
	mut total := stored_total(mut db)!
	opts := StoreOptions{
		blksize:      block_size(config.dir)
		no_compress:  config.no_compress
		small_chunks: config.small_chunks
	}

	walker := new_walker(config)
	paths := walker.paths()
	mut seen := map[string]bool{}
	for path in paths {
		seen[path] = true
	}

	// The paths that are gone, and are recorded as deleted at the end. A new
	// file with the same contents (SHA-256) as one of them is reported as a
	// move of it. Its history is still a delete of the old path and a new
	// path, so either can be restored as it was. Empty files aren't matched,
	// since any two of them are the same.
	mut gone := latest.keys().filter(!latest[it].deleted && it !in seen)
	gone.sort()
	mut gone_by_sha := map[string][]string{}
	for path in gone {
		v := latest[path]
		if v.size > 0 && walker.covers(path) {
			gone_by_sha[v.sha256] << path
		}
	}
	mut moved := map[string]bool{}

	mut w := new_index_writer(mut db, now) or { return at(.write_index, err) }

	for path in paths {
		st := file_stat(walker.abs(path)) or {
			log('skipped  ${path}: ${err}')
			result.skipped++
			continue
		}
		prev := latest[path] or { FileVersion{} }
		if prev.version > 0 && !prev.deleted && prev.size == st.size && prev.modified == st.mtime_us {
			result.unchanged++
			continue
		}

		// Each file is one transaction: its new chunk files are written first,
		// then its rows (and the chunks stored in the index) are committed
		// together. If backup is killed, the index never points at a missing
		// chunk. The chunk files of at most one file can be left without rows,
		// and the next backup records them.
		room := if config.max_size == unlimited { unlimited } else { config.max_size - total }
		w.begin() or { return at(.write_index, err) }
		file := store_file(walker.abs(path), path, config.dir, objects, room, opts, mut
			w) or {
			w.rollback()
			if err is StageError && err.stage == .read_source {
				log('skipped  ${path}: ${err.msg()}')
				result.skipped++
				continue
			}
			// Everything backed up so far is committed, and this file's chunks
			// were removed again, so running backup again carries on from here.
			stage := if err is StageError { err.stage } else { Stage.write_object }
			return stage_error(stage, 'backup stopped: ${err.msg()}; ${result.new + result.changed} files were backed up before stopping')
		}

		new_manifest := file.manifest != '' && file.manifest !in manifests
		w.finish_file(path, prev.version + 1, st, file, new_manifest) or {
			for o in file.new_objects {
				if !o.in_index {
					remove_object(config.dir, o.sha)
				}
			}
			return at(.write_index, err)
		}
		for o in file.new_objects {
			objects[o.sha] = StoredObject{
				size:        o.size
				compression: o.compression
				in_index:    o.in_index
			}
			total += o.stored_size
		}
		if new_manifest {
			manifests[file.manifest] = true
		}
		if prev.version == 0 || prev.deleted {
			if from := take_move(mut gone_by_sha, file.sha256, st.size) {
				moved[from] = true
				log('moved    ${from} -> ${path}')
				result.moved++
			} else {
				log('new      ${path}')
				result.new++
			}
		} else {
			log('changed  ${path}')
			result.changed++
		}
	}

	w.begin() or { return at(.write_index, err) }
	for path in gone {
		// A path that's no longer included (or is now excluded) wasn't deleted,
		// so its history is kept as it is. cleanup --excluded removes it.
		if !walker.covers(path) {
			result.excluded++
			continue
		}
		w.add_delete(path, latest[path].version + 1) or { return at(.write_index, err) }
		if path !in moved {
			log('deleted  ${path}')
			result.deleted++
		}
	}

	w.commit() or { return at(.write_index, err) }
	result.pruned += prune(mut db, config, now, log)!.versions
	return result
}

// take_move is the first gone path with the contents sha, which is removed
// so that it's only matched once.
fn take_move(mut gone_by_sha map[string][]string, sha string, size i64) ?string {
	if size == 0 {
		return none
	}
	paths := gone_by_sha[sha] or { return none }
	if paths.len == 0 {
		return none
	}
	gone_by_sha[sha] = paths[1..]
	return paths[0]
}

struct NewObject {
	sha         string
	size        i64
	stored_size i64
	compression string
	in_index    bool // inserted into the index, not written as a file
}

// StoredFile is a file whose chunks are all in the backup folder, but which
// isn't in the index yet.
struct StoredFile {
mut:
	sha256      string // of the whole file
	manifest    string // empty for a file that's one chunk
	chunks      []string
	new_objects []NewObject
	new_bytes   i64
}

// store_file reads path (stored as name, relative to the root) once: it's split into chunks, each chunk that isn't
// stored yet is written, and the whole file is hashed. objects is every chunk
// already in the index, and room is how many more bytes can be stored. If
// anything fails, the chunks it wrote are removed again (no row refers to
// them yet). Chunks that are stored in the index are inserted with w, in the
// file's transaction, which the caller rolls back on an error.
fn store_file(path string, name string, dir string, objects map[string]StoredObject, room i64, opts StoreOptions, mut w IndexWriter) !StoredFile {
	mut file := StoredFile{}
	store_chunks(path, name, dir, objects, room, opts, mut w, mut file) or {
		for o in file.new_objects {
			if !o.in_index {
				remove_object(dir, o.sha)
			}
		}
		return err
	}
	return file
}

fn store_chunks(path string, name string, dir string, objects map[string]StoredObject, room i64, opts StoreOptions, mut w IndexWriter, mut file StoredFile) ! {
	mut c := new_chunker(path) or { return at(.read_source, err) }
	defer {
		c.close()
	}
	mut whole := sha256.new()
	mut written := map[string]bool{}
	for {
		chunk, ok := c.next() or { return at(.read_source, err) }
		if !ok {
			break
		}
		whole.write(chunk) or { return at(.read_source, err) }
		sha := sha256.sum(chunk).hex()
		file.chunks << sha
		if sha in objects || sha in written {
			continue
		}

		data, compression := encode_chunk(name, sha, chunk, opts) or {
			return at(.compress, err)
		}
		check_room(name, file.new_bytes + data.len, room)!
		o := NewObject{
			sha:         sha
			size:        chunk.len
			stored_size: data.len
			compression: compression
			in_index:    in_index(chunk.len, opts.small_chunks)
		}
		if o.in_index {
			w.insert_object(o, data) or { return at(.write_index, err) }
		} else {
			write_object(dir, sha, data)!
		}
		written[sha] = true
		file.new_objects << o
		file.new_bytes += data.len
	}

	file.sha256 = whole.sum([]u8{}).hex()
	if file.chunks.len > 1 {
		file.manifest = sha256.sum(file.chunks.join('').bytes()).hex()
	} else {
		// A file that's one chunk is its own object.
		file.chunks = []
	}
}

// IndexWriter adds the versions and objects of one backup run.
struct IndexWriter {
mut:
	db             &vsql.Connection
	backed_up      vsql.Value
	insert_file    vsql.PreparedStmt
	insert_deleted vsql.PreparedStmt
	insert_object  vsql.PreparedStmt
	insert_part    vsql.PreparedStmt
}

fn new_index_writer(mut db vsql.Connection, now i64) !IndexWriter {
	return IndexWriter{
		db:             db
		backed_up:      vsql.new_timestamp_value(us_to_timestamp(now))!
		insert_file:    db.prepare('INSERT INTO files
			(path, version, size, modified, sha256, manifest, deleted, backed_up)
			VALUES (?, ?, ?, ?, ?, ?, FALSE, ?)')!
		insert_deleted: db.prepare('INSERT INTO files
			(path, version, deleted, backed_up) VALUES (?, ?, TRUE, ?)')!
		insert_object:  db.prepare('INSERT INTO objects
			(sha256, size, stored_size, compression, data) VALUES (?, ?, ?, ?, ?)')!
		insert_part:    db.prepare('INSERT INTO parts (manifest, seq, sha256) VALUES (?, ?, ?)')!
	}
}

fn (mut w IndexWriter) begin() ! {
	w.db.query('START TRANSACTION')!
}

fn (mut w IndexWriter) commit() ! {
	w.db.query('COMMIT')!
}

fn (mut w IndexWriter) rollback() {
	w.db.query('ROLLBACK') or {}
}

// finish_file records a new version of path, with its new chunk files and
// manifest, and commits the transaction that store_file started.
fn (mut w IndexWriter) finish_file(path string, version int, st FileStat, file StoredFile, new_manifest bool) ! {
	w.write_file(path, version, st, file, new_manifest) or {
		w.rollback()
		return err
	}
	w.commit() or {
		w.rollback()
		return err
	}
}

// insert_object adds a chunk. data is what's stored in the index for a chunk
// in the index, and none for a chunk file.
fn (mut w IndexWriter) insert_object(o NewObject, data ?[]u8) ! {
	w.insert_object.query({
		'?1': vsql.new_varchar_value(o.sha)
		'?2': vsql.new_bigint_value(o.size)
		'?3': vsql.new_bigint_value(o.stored_size)
		'?4': vsql.new_varchar_value(o.compression)
		'?5': blob_value(data)
	})!
}

fn (mut w IndexWriter) write_file(path string, version int, st FileStat, file StoredFile, new_manifest bool) ! {
	for o in file.new_objects {
		if !o.in_index {
			w.insert_object(o, none)!
		}
	}
	if new_manifest {
		for i, sha in file.chunks {
			w.insert_part.query({
				'?1': vsql.new_varchar_value(file.manifest)
				'?2': vsql.new_integer_value(i)
				'?3': vsql.new_varchar_value(sha)
			})!
		}
	}
	w.insert_file.query({
		'?1': vsql.new_varchar_value(path)
		'?2': vsql.new_integer_value(version)
		'?3': vsql.new_bigint_value(st.size)
		'?4': vsql.new_timestamp_value(us_to_timestamp(st.mtime_us))!
		'?5': vsql.new_varchar_value(file.sha256)
		'?6': if file.manifest == '' {
			vsql.new_null_value(.is_varchar)
		} else {
			vsql.new_varchar_value(file.manifest)
		}
		'?7': w.backed_up
	})!
}

fn (mut w IndexWriter) add_delete(path string, version int) ! {
	w.insert_deleted.query({
		'?1': vsql.new_varchar_value(path)
		'?2': vsql.new_integer_value(version)
		'?3': w.backed_up
	})!
}

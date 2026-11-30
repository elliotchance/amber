module main

import compress.szip
import flag
import json2
import os

// releases_api_url lists the releases, newest first, with the zips of each one.
// AMBER_RELEASES_API_URL replaces it for the tests (see tests/up.sh).
fn releases_api_url() string {
	return os.getenv_opt('AMBER_RELEASES_API_URL') or {
		'https://api.github.com/repos/elliotchance/amber/releases?per_page=100'
	}
}

// A Release is the part of a release in the GitHub API that's needed to find
// its zip.
struct Release {
	tag_name string
	assets   []ReleaseAsset
}

struct ReleaseAsset {
	name                 string
	browser_download_url string
}

// cmd_up replaces the running amber with the latest release for this OS and
// CPU (the same one as install.sh), downloaded with curl.
fn cmd_up(args []string) ! {
	mut fp := flag.new_flag_parser(args)
	force := fp.bool('force', `f`, false, '')
	fp.finalize() or { return at(.usage, err) }

	if !is_release(amber_version) && !force {
		return stage_error(.usage, 'this amber (${amber_version}) was not built for a release, use --force to replace it with the latest release')
	}

	curl := os.find_abs_path_of_executable('curl') or {
		return stage_error(.update, 'curl must be installed to download the latest release')
	}

	tmp := os.join_path(os.temp_dir(), 'amber-up-${os.getpid()}')
	os.mkdir_all(tmp) or { return at(.update, err) }
	defer {
		os.rmdir_all(tmp) or {}
	}

	version, url := latest_release(curl, tmp) or { return at(.update, err) }
	if version == amber_version && !force {
		println('amber ${amber_version} is already the latest release')
		return
	}

	name := 'amber-${release_platform()}'
	zip := os.join_path(tmp, '${name}.zip')
	println('Downloading ${name}.zip (${version})')
	run_curl(curl, ['-fsSL', '-o', zip, url]) or { return at(.update, err) }
	out := os.join_path(tmp, 'zip')
	os.mkdir_all(out) or { return at(.update, err) }
	szip.extract_zip_to_dir(zip, out) or {
		return stage_error(.update, 'cannot unzip ${name}.zip: ${err}')
	}

	exe := os.executable()
	replace_executable(exe, os.join_path(out, 'amber')) or { return at(.update, err) }
	println('Replaced ${exe} with amber ${version}')
}

// latest_release returns the version and the zip URL of the newest release
// that has a zip for this OS and CPU. A release is only published once every
// zip is built, but one that's being published may not have them all yet.
fn latest_release(curl string, tmp string) !(string, string) {
	path := os.join_path(tmp, 'releases.json')
	run_curl(curl, ['-fsSL', '-o', path, releases_api_url()])!
	text := os.read_file(path)!
	releases := json2.decode[[]Release](text) or {
		return error('cannot read the releases: ${err}')
	}
	name := 'amber-${release_platform()}.zip'
	for release in releases {
		for asset in release.assets {
			if asset.name == name {
				return release.tag_name, asset.browser_download_url
			}
		}
	}

	return error("there's no release with a zip for ${release_platform()} yet")
}

// is_release is true for the version of a release, such as "v1.2.3". Any other
// build is "dev", or "dev-" and its commit (see .github/workflows/ci.yml).
fn is_release(version string) bool {
	return version.starts_with('v') && !version.contains('-')
}

// release_platform is the end of the name of a release zip, such as
// "macos-arm64".
fn release_platform() string {
	os_name := $if macos { 'macos' } $else { 'linux' }
	arch := $if arm64 { 'arm64' } $else { 'x86-64' }
	return '${os_name}-${arch}'
}

// run_curl runs curl with args, and returns what it prints.
fn run_curl(curl string, args []string) !string {
	mut p := os.new_process(curl)
	p.set_args(args)
	p.set_redirect_stdio()
	p.wait()
	output := p.stdout_slurp()
	errors := p.stderr_slurp()
	code := p.code
	p.close()
	if code != 0 {
		return error('cannot download ${args.last()}: ${errors.trim_space()}')
	}
	return output
}

// replace_executable replaces exe with the file at path. It's copied next to
// exe first, so that the rename is on the same file system and replaces exe in
// one step. The running amber keeps the old file.
fn replace_executable(exe string, path string) ! {
	new := '${exe}.new'
	os.cp(path, new) or { return error('cannot write ${new}: ${err}') }
	os.chmod(new, 0o755) or {}
	os.rename(new, exe) or {
		os.rm(new) or {}
		return error('cannot replace ${exe}: ${err}')
	}
}

///|
const UNIX_FILE_TYPE_MASK = 0xF000

///|
const UNIX_DIRECTORY = 0x4000

///|
const UNIX_SYMLINK = 0xA000

///|
const UNIX_REGULAR_FILE = 0x8000

///|
const UNIX_PERMISSIONS_MASK = 0o777

///|
fn entry_path(root : @path.Path, name : String) -> @path.Path raise {
  let normalized = name.replace_all(old="\\", new="/")
  guard !normalized.has_prefix("/") &&
    !normalized.contains(":") &&
    !normalized.contains("\u{0}") &&
    !normalized.split("/").any(part => part == "..") else {
    fail("Archive entry escapes its extraction directory")
  }
  root / @path.Path(normalized)
}

///|
fn is_within(
  path : @path.Path,
  root : @path.Path,
) -> Bool raise @path.ResolveError {
  is_local(path.relative(base=root))
}

///|
fn is_local(relative : @path.Path) -> Bool {
  let text = relative.to_string()
  !relative.is_absolute() &&
  text != ".." &&
  !text.has_prefix("../") &&
  !text.has_prefix("..\\")
}

///|
async fn unpack_zip(
  archive_path : @path.Path,
  destination : @path.Path,
  prefix : String,
) -> Unit {
  let selected = entry_path(destination, prefix)
  let contents = @zip.read_all(
    @fs.read_binary(archive_path.to_string()),
    limits=@zip.ReadLimits(
      max_package_bytes=268435456,
      max_entries=100000,
      max_entry_uncompressed_bytes=134217728,
      max_total_uncompressed_bytes=536870912,
    ),
    cancelled=@async.is_being_cancelled,
  )
  let mut found_prefix = selected
    .relative(base=destination)
    .to_string()
    .is_empty()
  let links : Array[(@path.Path, String)] = []
  // Links are installed last, so archive paths cannot traverse a previously
  // extracted link while writing another entry.
  for entry in contents.entries() {
    let relative = entry_path(destination, entry.name()).relative(base=selected)
    guard is_local(relative) else { continue }
    found_prefix = true
    let path = destination / relative
    let mode = if entry.creator_system() == 3 {
      (entry.external_attributes() >> 16).reinterpret_as_int()
    } else {
      0
    }
    if entry.name().has_suffix("/") ||
      (mode & UNIX_FILE_TYPE_MASK) == UNIX_DIRECTORY {
      @fs.mkdir(path.to_string(), recursive=true, allow_existing=true)
      continue
    }
    guard !relative.to_string().is_empty() else {
      fail("The archive prefix must select a directory inside the archive")
    }
    @fs.mkdir(path.dirname().to_string(), recursive=true, allow_existing=true)
    if (mode & UNIX_FILE_TYPE_MASK) == UNIX_SYMLINK {
      let target = @utf8.decode(entry.data())
      guard !@path.Path(target).is_absolute() && !target.contains(":") else {
        fail("Archive link must be relative")
      }
      let resolved = path.dirname() / @path.Path(target)
      guard is_within(resolved, destination) else {
        fail("Archive link escapes its extraction directory")
      }
      links.push((path, target))
    } else {
      guard (mode & UNIX_FILE_TYPE_MASK) == 0 ||
        (mode & UNIX_FILE_TYPE_MASK) == UNIX_REGULAR_FILE else {
        fail("Unsupported archive entry type")
      }
      @fs.write_binary(path.to_string(), entry.data(), create_mode=CreateNew)
      if !(@async.platform is Windows) && (mode & UNIX_PERMISSIONS_MASK) != 0 {
        @fs.chmod(path.to_string(), mode & UNIX_PERMISSIONS_MASK)
      }
    }
  }
  guard found_prefix else {
    fail("The archive prefix must select a directory inside the archive")
  }
  for (path, target) in links {
    @fs.symlink(target~, path.to_string())
  }
  if !links.is_empty() {
    let real_root = @path.Path(@fs.realpath(destination.to_string()))
    for (path, _) in links {
      let resolved = @path.Path(@fs.realpath(path.to_string()))
      guard is_within(resolved, real_root) else {
        fail("Resolved archive link escapes its extraction directory")
      }
    }
  }
}

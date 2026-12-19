///|
/// Required install paths and runtime files to export.
#derive(FromJson, ToJson)
pub(all) struct Layout {
  required : Array[String]
  export_files : Array[String]?
}

///|
pub struct Artifact {
  root : @path.Path
  priv layout : Layout
}

///|
pub async fn Layout::inspect(self : Layout, root : @path.Path) -> Artifact {
  let root = root.resolve()
  guard @fs.exists(root.to_string()) && @fs.kind(root.to_string()) is Directory else {
    fail("Artifact path is not a directory: \{root}")
  }
  for file in self.required {
    let required = entry_path(root, file).to_string()
    guard @fs.exists(required) && @fs.kind(required) is Regular else {
      fail("Artifact is missing \{file} in \{root}")
    }
  }
  { root, layout: self, }
}

///|
pub async fn copy_file(source : @path.Path, destination : @path.Path) -> Unit {
  let input = @fs.open(source.to_string(), mode=ReadOnly)
  defer input.close()
  @fs.mkdir(
    destination.dirname().to_string(),
    recursive=true,
    allow_existing=true,
  )
  let temporary = destination.dirname() / @path.Path(".copy-\{nonce()}")
  {
    let output = @fs.open(
      temporary.to_string(),
      mode=WriteOnly,
      create_mode=CreateNew,
    )
    errdefer @async.protect_from_cancel(() => {
      @fs.remove(temporary.to_string(), allow_missing=true)
    })
    defer output.close()
    output.write_reader(input)
  }
  defer @async.protect_from_cancel(() => {
    @fs.remove(temporary.to_string(), allow_missing=true)
  })
  @fs.rename(temporary.to_string(), destination.to_string(), replace=true)
}

///|
/// Export files by basename. An export pattern can contain one wildcard in
/// the filename, for groups such as versioned shared libraries.
pub async fn Artifact::export_to(
  self : Artifact,
  destination : @path.Path,
) -> Unit {
  guard !is_within(destination.resolve(), self.root) else {
    fail("Export destination must be outside the artifact")
  }
  @fs.mkdir(destination.to_string(), recursive=true, allow_existing=true)
  let destination = @path.Path(@fs.realpath(destination.to_string()))
  guard !is_within(destination, @path.Path(@fs.realpath(self.root.to_string()))) else {
    fail("Export destination must be outside the artifact")
  }
  guard self.layout.export_files is Some(patterns) else { return }
  let files = self.resolve_export_files(patterns)
  if files is [file] {
    copy_file(file, destination / @path.Path(file.basename().to_owned()))
    return
  }
  publish_export(files, destination)
}

///|
async fn Artifact::resolve_export_files(
  self : Artifact,
  patterns : Array[String],
) -> Array[@path.Path] {
  let files : Array[@path.Path] = []
  for pattern in patterns {
    let path = entry_path(self.root, pattern)
    let name = path.basename()
    let directory = path.dirname()
    if name.find("*") is Some(star) {
      let before = name[:star]
      let after = name[star + 1:]
      guard !after.contains("*") else {
        fail("Export supports one wildcard per filename")
      }
      let matches = @fs.readdir(directory.to_string()).filter(file => {
        file.has_prefix(before) &&
        file.has_suffix(after) &&
        file.length() >= before.length() + after.length()
      })
      guard !matches.is_empty() else {
        fail("No artifact files match: \{pattern}")
      }
      for file in matches {
        let file = @path.Path(file)
        files.push(directory / file)
      }
    } else {
      files.push(path)
    }
  }
  files
}

///|
async fn publish_export(
  files : Array[@path.Path],
  destination : @path.Path,
) -> Unit {
  let stage = destination / @path.Path(".export-\{nonce()}")
  let next = stage / "next"
  let previous = stage / "previous"
  @fs.mkdir(stage.to_string())
  let mut keep_backups = false
  defer @async.protect_from_cancel(() => {
    if !keep_backups {
      @fs.remove(stage.to_string(), recursive=true)
    }
  })
  @fs.mkdir(previous.to_string())
  let names : Array[@path.Path] = []
  for file in files {
    let name = @path.Path(file.basename().to_owned())
    if names.contains(name) {
      fail("Duplicate runtime: \{name}")
    }
    names.push(name)
    copy_file(file, next / name)
  }
  // Roll back already published files if a later destination is locked.
  @async.protect_from_cancel(() => {
    let moved : Array[@path.Path] = []
    let published : Array[@path.Path] = []
    errdefer @async.protect_from_cancel(() => {
      keep_backups = true
      for name in published {
        if !moved.contains(name) {
          @fs.remove((destination / name).to_string())
        }
      }
      for name in moved {
        @fs.rename(
          (previous / name).to_string(),
          (destination / name).to_string(),
          replace=true,
        )
      }
      keep_backups = false
    })
    for name in names {
      let target = (destination / name).to_string()
      if @fs.exists(target) {
        guard @fs.kind(target, follow_symlink=false) is Regular else {
          fail("Refusing to replace non-file: \{target}")
        }
        @fs.rename(target, (previous / name).to_string())
        moved.push(name)
      }
      @fs.rename((next / name).to_string(), target)
      published.push(name)
    }
  })
}

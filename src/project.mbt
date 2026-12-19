///|
/// Open the artifact store from a standalone module or workspace root.
/// An explicit target directory is resolved from the current directory,
/// just like Moon's --target-dir.
pub async fn project_store(
  name : String,
  target_dir? : @path.Path,
  selection? : (Host, String),
  offline~ : Bool = false,
) -> Store {
  if target_dir is Some(directory) {
    return Store(directory, name, selection?, offline~)
  }
  let cwd = @path.Path(@fs.realpath("."))
  guard @fs.exists((cwd / "moon.work").to_string()) ||
    @fs.exists((cwd / "moon.mod").to_string()) else {
    fail(
      "Run setup from the directory containing moon.work (workspace) or moon.mod (standalone module), or pass --target-dir",
    )
  }
  Store(cwd / "_build", name, selection?, offline~)
}

///|
/// Publish a validated artifact to the native prebuild hook. A failed
/// installation leaves the previous selection available to Moon.
async fn Store::select(
  self : Store,
  artifact : Artifact,
  host : Host,
  sdk_version : String,
  build_key? : String,
) -> Unit {
  let record : Json = {
    "schema_version": 1,
    "build_key": match build_key {
      Some(key) => Json::string(key)
      None => Json::null()
    },
    "sdk_version": sdk_version,
    "os": host.os,
    "arch": host.arch,
    "path": artifact.root.to_string(),
    "layout": @json.to_json(artifact.layout),
  }
  let temporary = self.root / @path.Path(".selection-\{nonce()}")
  defer @fs.remove(temporary.to_string(), allow_missing=true)
  @fs.write_text(
    temporary.to_string(),
    record.stringify(),
    create_mode=CreateNew,
  )
  @fs.rename(
    temporary.to_string(),
    (self.root / @path.Path("selection-\{host.target}.json")).to_string(),
    replace=true,
  )
}

///|
async fn Store::read_selection(self : Store, host : Host) -> String? {
  let path = self.root / @path.Path("selection-\{host.target}.json")
  if !@fs.exists(path.to_string()) {
    return None
  }
  Some(@fs.read_text(path.to_string()))
}

///|
fn matching_selection(
  snapshot : String?,
  host : Host,
  sdk_version : String,
) -> Json? raise {
  guard snapshot is Some(text) else { return None }
  let record = @json.parse(text)
  if record
    is {
      "schema_version": 1,
      "sdk_version": String(version),
      "os": String(os),
      "arch": String(arch),
      ..
    } &&
    version == sdk_version &&
    os == host.os &&
    arch == host.arch {
    return Some(record)
  }
  None
}

///|
/// Choose the restore recipe without holding the setup lock. Verify the
/// selection again under the lock before changing the installation.
pub async fn Store::for_reinstall(self : Store) -> (Store, String?) {
  let store = { ..self, offline: true, }
  guard self.selection is Some((host, version)) else { return (store, None) }
  // Keep the unfiltered record: both an archive and a version mismatch lack a usable key.
  let snapshot = self.read_selection(host)
  let key = match matching_selection(snapshot, host, version) {
    Some({ "build_key": String(key), .. }) => {
      guard valid_id(key, length=64) else {
        fail("Invalid build key. Run setup again.")
      }
      Some(key)
    }
    _ => None
  }
  ({ ..store, restore: Some((host, snapshot)), }, key)
}

///|
/// Export only a selection for the exact SDK expected by this setup.
pub async fn Store::selected(
  self : Store,
  host : Host,
  sdk_version : String,
  override_path? : (String, String),
) -> Artifact {
  guard matching_selection(self.read_selection(host), host, sdk_version)
    is Some({ "path": String(root), "layout": layout, .. }) &&
    @path.Path(root).is_absolute() else {
    fail("Expected SDK \{sdk_version} for \{host.target}. Run setup again.")
  }
  let layout : Layout = @json.from_json(layout)
  if override_path is Some((name, value)) {
    let external = @path.Path(value)
    guard external.is_absolute() &&
      @fs.exists(value) &&
      @fs.realpath(value) == @fs.realpath(root) else {
      fail(
        "\{name} overrides the project SDK. Unset \{name} and rebuild before staging, or package the external runtime manually.",
      )
    }
  }
  layout.inspect(@path.Path(root))
}

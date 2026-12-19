///|
#derive(FromJson, ToJson)
pub(all) struct Archive {
  url : String
  sha256 : String
  prefix : String
}

///|
pub struct Store {
  root : @path.Path
  priv selection : (Host, String)?
  priv restore : (Host, String?)?
  offline : Bool
}

///|
/// Keep each dependency's cache and lock under the project's build directory.
pub fn Store::Store(
  build_dir : @path.Path,
  name : String,
  selection? : (Host, String),
  offline~ : Bool = false,
) -> Store raise {
  guard !name.is_empty() &&
    name
    .iter()
    .all(c => (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') else {
    fail("Invalid artifact name: \{name}")
  }
  {
    root: build_dir.resolve() / ".artifacts" / @path.Path(name),
    offline,
    selection,
    restore: None,
  }
}

///|
fn nonce() -> String {
  @env.rand(12).unwrap().to_array().map(Byte::to_hex).join("")
}

///|
async fn report(message : String) -> Unit noraise {
  @stdio.stderr.text.write("\{message}\n") catch {
    _ => ()
  }
}

///|
pub fn cache_key(recipe : Json) -> String {
  digest_text(recipe.stringify())
}

///|
fn valid_id(id : String, length~ : Int32 = 24) -> Bool {
  id.length() == length &&
  id.iter().all(c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))
}

///|
/// Reuse a validated installation or materialize it from local or remote inputs.
pub async fn Store::install(
  self : Store,
  recipe : Json,
  layout : Layout,
  materialize : async (@path.Path, @path.Path) -> Unit,
) -> Artifact {
  let key = cache_key(recipe)
  self.with_lock(async fn() {
    if self.cached(key, layout) is Some(artifact) {
      return (artifact, "Reusing")
    }
    self.stage(key, layout, materialize)
  })
}

///|
/// Materialize again even when the current installation is valid.
pub async fn Store::refresh(
  self : Store,
  recipe : Json,
  layout : Layout,
  materialize : async (@path.Path, @path.Path) -> Unit,
) -> Artifact {
  self.with_lock(async fn() {
    self.stage(cache_key(recipe), layout, materialize)
  })
}

///|
/// Reuse a validated installation or build in the current work directory.
pub async fn Store::install_build(
  self : Store,
  recipe : Json,
  layout : Layout,
  build : async (@path.Path, @path.Path, @path.Path) -> Unit,
) -> Artifact {
  let key = cache_key(recipe)
  self.with_lock(build_key=key, async fn() {
    if self.cached(key, layout) is Some(artifact) {
      return (artifact, "Reusing")
    }
    let work = self.current_work(key)
    self.stage(key, layout, async fn(output, prefix) {
      build(work, output, prefix)
    })
  })
}

///|
/// Only switch to the new working directory after validating its installation.
pub async fn Store::refresh_build(
  self : Store,
  recipe : Json,
  layout : Layout,
  build : async (@path.Path, @path.Path, @path.Path) -> Unit,
) -> Artifact {
  let key = cache_key(recipe)
  self.with_lock(build_key=key, async fn() {
    let generation = nonce()
    let work = self.root / "work" / @path.Path(generation)
    self.stage(key, layout, new_work=generation, async fn(output, prefix) {
      build(work, output, prefix)
    })
  })
}

///|
/// Restore from a previously selected build or a key computed from the recipe.
pub async fn Store::reinstall_build(
  self : Store,
  key : String,
  layout : Layout,
  restore : async (@path.Path, @path.Path) -> Unit,
) -> Artifact {
  guard valid_id(key, length=64) else {
    fail("Invalid build key. Run setup again.")
  }
  self.with_lock(build_key=key, async fn() {
    let work = self.current_work(key)
    self.stage(key, layout, async fn(output, _) { restore(work, output) })
  })
}

///|
async fn Store::current_work(self : Store, key : String) -> @path.Path {
  let builds = self.root / "work"
  let pointer = builds / @path.Path("\{key}.current")
  if !@fs.exists(pointer.to_string()) {
    return builds / @path.Path(key)
  }
  let saved = @fs.read_text(pointer.to_string())
  guard valid_id(saved) else {
    fail("Invalid build cache. Run setup with --refresh.")
  }
  builds / @path.Path(saved)
}

///|
async fn Store::with_lock(
  self : Store,
  build_key? : String,
  run : async () -> (Artifact, String),
) -> Artifact {
  @fs.mkdir(self.root.to_string(), recursive=true, allow_existing=true)
  let lock = @fs.open(
    (self.root / ".setup.lock").to_string(),
    mode=ReadWrite,
    create_mode=OpenOrCreate,
  )
  defer lock.close()
  lock.lock(Exclusive)
  defer lock.unlock()
  if self.restore is Some((host, snapshot)) &&
    self.read_selection(host) != snapshot {
    fail("The selected SDK changed during recovery. Run --reinstall again.")
  }
  let (artifact, action) = run()
  if self.selection is Some((host, version)) {
    self.select(artifact, host, version, build_key?)
  }
  report("\{action} artifact: \{artifact.root}")
  artifact
}

///|
async fn Store::cached(
  self : Store,
  key : String,
  layout : Layout,
) -> Artifact? {
  let installed = self.root / "installed" / @path.Path(key)
  let current = installed / "current"
  if @fs.exists(current.to_string()) {
    let generation = @fs.read_text(current.to_string())
    if valid_id(generation) {
      let prefix = installed / @path.Path(generation) / "files"
      let cached = Some(layout.inspect(prefix)) catch {
        Failure(_) => None
        error => raise error
      }
      if cached is Some(artifact) {
        return Some(artifact)
      }
    }
    report("Repairing artifact: \{installed}")
  }
  None
}

///|
async fn Store::stage(
  self : Store,
  key : String,
  layout : Layout,
  new_work? : String,
  materialize : async (@path.Path, @path.Path) -> Unit,
) -> (Artifact, String) {
  let installed = self.root / "installed" / @path.Path(key)
  let current = installed / "current"
  // Existing selections can still be in use, including loaded Windows DLLs.
  // Publish a fresh generation without touching the previous one.
  let generation = new_work.unwrap_or_else(nonce)
  let destination = installed / @path.Path(generation)
  let prefix = destination / "files"
  let stage = self.root / "staging" / @path.Path(generation)
  let mut registered = false
  errdefer @async.protect_from_cancel(() => {
    if new_work is Some(id) && !registered {
      let work = self.root / "work" / @path.Path(id)
      @fs.remove(work.to_string(), recursive=true, allow_missing=true)
    }
  })
  @fs.mkdir(stage.to_string(), recursive=true)
  defer @async.protect_from_cancel(() => {
    @fs.remove(stage.to_string(), recursive=true, allow_missing=true)
  })
  let staged = stage / "files"
  materialize(staged, prefix)
  let artifact = layout.inspect(staged)
  @fs.mkdir(installed.to_string(), recursive=true, allow_existing=true)
  @async.protect_from_cancel(() => {
    @fs.rename(stage.to_string(), destination.to_string())
    if new_work is Some(id) {
      let build_pointer = self.root / "work" / @path.Path("\{key}.current")
      let temp = destination / "build-pointer"
      @fs.write_text(temp.to_string(), id)
      @fs.rename(temp.to_string(), build_pointer.to_string(), replace=true)
      registered = true
    }
    let pointer = destination / "pointer"
    @fs.write_text(pointer.to_string(), generation)
    @fs.rename(pointer.to_string(), current.to_string(), replace=true)
  })
  ({ ..artifact, root: prefix, }, "Installed")
}

///|
/// Extract the selected archive directory into a fresh destination.
/// Use a staging path when the result needs to be published atomically.
pub async fn Store::extract(
  self : Store,
  archive : Archive,
  destination : @path.Path,
) -> Unit {
  let input = self.fetch(archive)
  let destination = destination.resolve()
  @fs.mkdir(destination.to_string())
  errdefer @async.protect_from_cancel(() => {
    @fs.remove(destination.to_string(), recursive=true, allow_missing=true)
  })
  unpack_zip(input, destination, archive.prefix)
}

///|
async test "Windows and Linux selections coexist in one project" {
  let root = @path.Path(@fs.tmpdir(prefix="sdk-hosts-"))
  defer @fs.remove(root.to_string(), recursive=true)
  let store = Store(root, "sdl")
  @fs.mkdir(store.root.to_string(), recursive=true)
  let layout : Layout = { required: [], export_files: None, }
  let windows : Host = {
    os: "windows",
    arch: "x86_64",
    target: "windows-x86_64",
  }
  let linux : Host = {
    os: "linux",
    arch: "x86_64",
    target: "linux-x86_64-gnu",
  }
  let sdk = store.install({ "test": true }, layout, async fn(prefix, _) {
    @fs.mkdir(prefix.to_string())
  })
  store.select(sdk, windows, "3.4.12")
  store.select(sdk, linux, "linux")
  assert_eq(store.selected(windows, "3.4.12").root, sdk.root)
  assert_eq(store.selected(linux, "linux").root, sdk.root)
  let file = (store.root / "selection-windows-x86_64.json").to_string()
  let saved = @fs.read_text(file)
  for
    invalid in [
      saved.replace_all(old="3.4.12", new="3.4.13"),
      saved.replace_all(old="3.4.12", new="3.5.0"),
      saved.replace_all(old="\"schema_version\":1", new="\"schema_version\":2"),
      saved.replace_all(old="\"schema_version\":1", new="\"format\":1"),
    ] {
    @fs.write_text(file, invalid)
    let rejected = try {
      ignore(store.selected(windows, "3.4.12"))
      false
    } catch {
      Failure(_) => true
      error => raise error
    }
    assert_true(rejected)
  }
  @fs.write_text((store.root / "selection.json").to_string(), saved)
  @fs.remove(file)
  let rejected = try {
    ignore(store.selected(windows, "3.4.12"))
    false
  } catch {
    Failure(_) => true
    error => raise error
  }
  assert_true(rejected)
}

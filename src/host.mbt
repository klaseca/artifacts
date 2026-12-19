///|
pub struct Host {
  os : String
  arch : String
  target : String
}

///|
pub async fn host() -> Host {
  let os = match @async.platform {
    Windows => "windows"
    Linux => "linux"
    MacOS => "macos"
    @types.Platform::.. => fail("Unsupported host operating system")
  }
  let machine = if @async.platform is Windows {
    @env.get_env_var("PROCESSOR_ARCHITECTURE").unwrap_or("")
  } else {
    @process.run("uname", ["-m"], stdout=Collect)
    .stdout_text()
    .trim()
    .to_owned()
  }
  let arch = match machine.to_lower() {
    "amd64" | "x86_64" => "x86_64"
    "arm64" | "aarch64" => "aarch64"
    "x86" | "i686" | "i386" => "x86"
    "arm" | "armv7l" => "arm"
    _ => fail("Unsupported host architecture: \{machine}")
  }
  let abi = if os == "linux" { "-\{linux_libc()}" } else { "" }
  { os, arch, target: "\{os}-\{arch}\{abi}", }
}

///|
async fn linux_libc() -> String {
  let result = @process.run(
    "ldd",
    ["--version"],
    stdout=Collect,
    stderr=Collect,
    accepted_exit_code=_ => true,
  )
  let version = "\{result.stdout_text()}\{result.stderr_text()}".to_lower()
  if version.contains("musl") {
    return "musl"
  }
  guard result.exit_code == 0 &&
    (
      version.contains("glibc") ||
      version.contains("gnu libc") ||
      version.contains("gnu c library")
    ) else {
    fail("Cannot identify Linux libc using ldd --version")
  }
  "gnu"
}

///|
pub fn Host::library_arch(self : Host) -> String {
  match self.arch {
    "x86_64" => "x64"
    "aarch64" => "arm64"
    arch => arch
  }
}

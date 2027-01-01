// Copyright (c) 1868 Charles Babbage
// Modernized by Robert "r0ml" Lefkowitz <code@liberally.net> in 2026

import System
import Darwin

public enum FileTime {
  case omit
  case now 
  case time(DateTime)
  
  var spec : timespec {
    switch self {
      case .omit:
        return timespec(tv_sec: 0, tv_nsec: Int(Darwin.UTIME_OMIT))
      case .now:
        return timespec(tv_sec: 0, tv_nsec: Int(Darwin.UTIME_NOW))
      case .time(let t):
        return t.timespec
    }
  }
}

/// The kinds of access to a file that can be checked for with ``FilePath/isAccessible(_:usingEffectiveIDs:)``.
public struct AccessMode: OptionSet, Sendable {
  public let rawValue: Int32
  public init(rawValue: Int32) { self.rawValue = rawValue }

  /// The file can be read.
  public static let read = AccessMode(rawValue: R_OK)
  /// The file can be written.
  public static let write = AccessMode(rawValue: W_OK)
  /// The file can be executed (or, for a directory, searched).
  public static let execute = AccessMode(rawValue: X_OK)
}

public let PATH_MAX = Int(Darwin.PATH_MAX)

public extension FilePath {
  
  #if !canImport(FoundationModels)
  func stat(followTargetSymlink: Bool = true) throws(Errno) -> Stat{
    return Stat(for: self, followTargetSymlink: followTargetSymlink)
  }
  #endif

  /// Whether this process can get at the file in the ways given (`faccessat(2)`); with none given, whether it exists.
  ///
  /// - Parameters:
  ///   - mode: The access to check for.
  ///   - usingEffectiveIDs: Check with the effective user and group IDs (as the system does when the process opens the
  ///     file), not the real ones.
  func isAccessible(_ mode: AccessMode = [], usingEffectiveIDs: Bool = true) -> Bool {
    faccessat(AT_FDCWD, self.string, mode.rawValue, usingEffectiveIDs ? AT_EACCESS : 0) == 0
  }

  /// Returns `true` if the path refers to a regular file (not following symlinks).
  ///
  /// - Throws: ``POSIXErrno`` if `lstat(2)` fails.
  func isRegularFile() throws(POSIXErrno) -> Bool {
    do {
      let statBuf = try self.stat(followTargetSymlink: false)
      return statBuf.type == .regular
    } catch(let e) {
      throw POSIXErrno(e.rawValue, fn: "stat", reason: string)
    }
    
  }

  /// Renames this path to `to`.
  ///
  /// - Parameter to: The destination path.
  /// - Throws: ``POSIXErrno`` if `rename(2)` fails.
  func rename(to: FilePath) throws(POSIXErrno) {
    let k = Darwin.rename(self.string, to.string)
    if k != 0 {
      throw POSIXErrno(fn: "rename")
    }
  }

  /// Returns `true` if the process has execute permission for this path.
  var isExecutable : Bool {
    return self.string.withPlatformString { cPath in
      access(cPath, X_OK) == 0
    }
  }

  /// Lists the names of all entries in this directory (excluding `.` and `..`).
  ///
  /// - Returns: An array of entry name strings.
  /// - Throws: ``POSIXErrno`` if `opendir(3)` or `readdir(3)` fails.
  func listDirectory() throws(POSIXErrno) -> [String] {
    let dirString = self.string

    guard let dp = opendir(dirString) else {
      throw POSIXErrno(fn: "opendir")
    }
    defer { closedir(dp) }

    var results: [String] = []
    results.reserveCapacity(64)

    errno = 0
    while let ent = readdir(dp) {
      let name = withUnsafePointer(to: &ent.pointee.d_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
          String(cString: $0)
        }
      }

      if name == "." || name == ".." {
        continue
      }

      results.append(name)
      errno = 0
    }

    if errno != 0 {
      throw POSIXErrno(fn: "readdir")
    }

    return results
  }

  /// Reads all bytes of this file and decodes them as a UTF-8 string.
  ///
  /// - Returns: The file contents as a `String`.
  /// - Throws: Any error from ``readAllBytes()``.
  func readAsString(encoding: IEncoding = .utf8) throws -> String {
    let k = try readAllBytes()
    return try encoding.toString(k)
  }

  /// Reads all bytes of this file.
  ///
  /// Uses `mmap(2)` for regular files (fast path) and falls back to a streaming
  /// read for pipes, devices, and other non-regular files.
  ///
  /// - Returns: A `[UInt8]` containing the full file contents.
  /// - Throws: Any `Errno` or ``POSIXErrno`` from the underlying calls.
  func readAllBytes() throws -> [UInt8] {
    if let mm = try? mmapRegularFile() {
      return mm
    }

    let fd = try FileDescriptor.open(self, .readOnly)
    defer { try? fd.close() }
    return try fd.readAllBytes()
  }

  // MARK: - mmap fast-path (regular files only)

  /// Returns the file contents via `mmap(2)`, copying them into a `[UInt8]`.
  ///
  /// Throws when the path does not refer to a regular file.
  private func mmapRegularFile() throws -> [UInt8] {
    try self.withPlatformString { cPath in
      let fd = Darwin.open(cPath, O_RDONLY)
      if fd < 0 { throw POSIXErrno(fn: "open") }
      defer { _ = Darwin.close(fd) }

      var st = Darwin.stat()
      if fstat(fd, &st) != 0 { throw POSIXErrno(fn: "fstat") }

      if (st.st_mode & S_IFMT) != S_IFREG {
        throw POSIXErrno(EINVAL, fn: "mmap", reason: "not a regular file")
      }

      if st.st_size == 0 { return [] }

      let length = Int(st.st_size)
      let mapped = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0)
      if mapped == MAP_FAILED { throw POSIXErrno(fn: "mmap") }
      defer { _ = munmap(mapped, length) }

      let ptr = mapped!.assumingMemoryBound(to: UInt8.self)
      return Array(UnsafeBufferPointer(start: ptr, count: length))
    }
  }

  /// Sets the POSIX permission bits on this path.
  ///
  /// - Parameters:
  ///   - p: The desired permissions.
  ///   - followTargetSymlink: When `false` (default), `lchmod(2)` is used so the symlink
  ///     itself is changed rather than its target.
  /// - Throws: ``POSIXErrno`` if the chmod call fails.
  func setPermissions(_ p : FilePermissions, followTargetSymlink: Bool = false) throws(POSIXErrno) {
    let f = followTargetSymlink ? chmod : lchmod
    if 0 != f(self.string, p.rawValue) {
      throw POSIXErrno(fn: "setPermissions", reason: self.string)
    }
  }

  /// Sets the BSD file flags (`chflags(2)`) on this path.
  ///
  /// - Parameters:
  ///   - f: The complete set of flags to apply (not a delta).
  ///   - followTargetSymlink: When `false` (default), `lchflags(2)` is used so the symlink
  ///     itself is changed rather than its target.
  /// - Throws: ``POSIXErrno`` if the call fails.
  func setFlags(_ f : FileFlags, followTargetSymlink: Bool = false) throws(POSIXErrno) {
    let g = followTargetSymlink ? chflags : lchflags
    if 0 != g(self.string, f.rawValue) {
      throw POSIXErrno(fn: "setFlags", reason: self.string)
    }
  }
  
  /// Changes the owner and/or the group of this path (`fchownat(2)`).
  ///
  /// - Parameters:
  ///   - user: The new owner; `nil` leaves the owner as it is.
  ///   - group: The new group; `nil` leaves the group as it is.
  ///   - followTargetSymlink: When `false` (default), a symlink at this path is changed itself rather than its target.
  /// - Throws: ``POSIXErrno`` if the call fails.
  func setOwner(user : UserID? = nil, group : GroupID? = nil, followTargetSymlink : Bool = false) throws(POSIXErrno) {
    // chown(2): an id of (uid_t)-1 or (gid_t)-1 means "leave unchanged"
    let u = user?.rawValue ?? uid_t.max
    let g = group?.rawValue ?? gid_t.max
    if 0 != fchownat(AT_FDCWD, self.string, u, g, followTargetSymlink ? 0 : AT_SYMLINK_NOFOLLOW) {
      throw POSIXErrno(fn: "setOwner", reason: self.string)
    }
  }

  /// Creates the single directory at this path with `mkdir(2)`; unlike ``createDirectory(_:)`` it makes no
  /// intermediate directories and fails (with `EEXIST`) if the path already exists, so a successful call means this
  /// call created it.
  ///
  /// - Parameter permissions: The mode of the new directory (before the umask).
  /// - Throws: ``POSIXErrno`` if `mkdir(2)` fails.
  func makeDirectory(_ permissions : FilePermissions) throws(POSIXErrno) {
    if 0 != mkdir(self.string, permissions.rawValue) {
      throw POSIXErrno(fn: "mkdir", reason: self.string)
    }
  }

  /// Removes the (empty) directory at this path with `rmdir(2)`.  Unlike ``removeTree()`` this does not recurse.
  ///
  /// - Parameter dataless: Remove the directory without first fetching it if it is a dataless one (one whose
  ///   contents are in the cloud), with `unlinkat(2)` and `AT_REMOVEDIR_DATALESS`; if the kernel doesn't take
  ///   that flag (`EINVAL`), `rmdir(2)` is used after all.
  /// - Throws: ``POSIXErrno`` if the removal fails (`ENOTEMPTY` if the directory has entries).
  func removeDirectory(dataless: Bool = false) throws(POSIXErrno) {
    if dataless {
      // AT_REMOVEDIR_DATALESS (<sys/fcntl.h>) isn't imported into Swift
      let removeDirectoryDataless : Int32 = 0x0100
      if 0 == unlinkat(AT_FDCWD, self.string, removeDirectoryDataless) { return }
      if errno != EINVAL {
        throw POSIXErrno(fn: "rmdir", reason: self.string)
      }
    }
    if 0 != rmdir(self.string) {
      throw POSIXErrno(fn: "rmdir", reason: self.string)
    }
  }

  /// Removes the non-directory at this path (file, symlink, ...) with `unlink(2)`.
  ///
  /// - Throws: ``POSIXErrno`` if `unlink(2)` fails.
  func removeFile() throws(POSIXErrno) {
    if 0 != unlink(self.string) {
      throw POSIXErrno(fn: "unlink", reason: self.string)
    }
  }

  /// Creates a symbolic link at this path pointing to `target`.
  ///
  /// - Parameter target: The path the symlink should point to.
  /// - Throws: ``POSIXErrno`` if `symlink(2)` fails.
  func createSymbolicLink(to target: FilePath) throws(POSIXErrno) {
    if 0 != symlink(target.string, self.string) {
      throw POSIXErrno(fn: "createSymbolicLink", reason: self.string)
    }
  }

  /// Creates a hard link at this path pointing to `target`.
  ///
  /// Uses `linkat(2)` with `AT_SYMLINK_NOFOLLOW_ANY` so that a symlink as the final
  /// component of `target` is linked directly (not followed).
  ///
  /// - Parameter target: The existing file to link to.
  /// - Throws: ``POSIXErrno`` if `linkat(2)` fails.
  func createHardLink(to target: FilePath) throws(POSIXErrno) {
    do {
      // a name without a directory is in the working directory
      let fromDirectory = target.removingLastComponent().string
      let toDirectory = self.removingLastComponent().string
      let fds = try FileDescriptor.open(toDirectory.isEmpty ? "." : toDirectory, .readOnly, options: .directory)
      let fdt = try FileDescriptor.open(fromDirectory.isEmpty ? "." : fromDirectory, .readOnly, options: .directory)
      defer {
        try? fds.close()
        try? fdt.close()
      }
      let tc = target.lastComponent
      let fc = self.lastComponent
      if 0 != Darwin.linkat(fdt.rawValue, tc?.string ?? "", fds.rawValue, fc?.string ?? "", Darwin.AT_SYMLINK_NOFOLLOW_ANY) {
        throw POSIXErrno(fn: "linkat")
      }
    } catch(let e as POSIXErrno) {
      throw e
    } catch(let e as Errno) {
      throw POSIXErrno(e.rawValue, fn: "linkat")
    } catch(let e) {
      throw POSIXErrno(errno, fn: "linkat", reason: e.localizedDescription)
    }
  }

  /// Creates this path as a directory, creating intermediate components as needed.
  ///
  /// - Parameter pr: The permissions to apply to each created directory.
  /// - Throws: ``POSIXErrno`` if any `mkdir(2)` call fails.
  func createDirectory(_ pr : FilePermissions) throws(POSIXErrno) {
    // FIXME: go the eother way -- check the full dir component first, then remove the last component until a directory exists -- then work forward creating directories
    var d = FilePath((self.root ?? FilePath.Root(".")).string)
    for p in self.components {
      d.append(p)
        if (try? d.stat(followTargetSymlink: true).type) == .directory { continue }
      if 0 != mkdir(d.string, pr.rawValue) {
        throw POSIXErrno(fn: "createDirectory")
      }
    }
  }

  /// Sets the access and modification timestamps of the file at this path.
  ///
  /// Passes `nil` for either parameter to leave that timestamp unchanged.  The symlink
  /// itself is updated (`AT_SYMLINK_NOFOLLOW`) rather than its target.
  ///
  /// - Parameters:
  ///   - modified: The new modification time, or `nil` to omit.
  ///   - accessed: The new access time, or `nil` to omit.
  /// - Throws: ``POSIXErrno`` if `utimensat(2)` fails.
  func setTimes(modified: FileTime = .omit, accessed: FileTime = .omit, followTargetSymlink: Bool = false) throws(POSIXErrno) {
    // let omit = timespec(tv_sec: 0, tv_nsec: Int(Darwin.UTIME_OMIT))
    var times : (timespec, timespec) = ( accessed.spec, modified.spec )
    if utimensat(AT_FDCWD, self.string, &times.0, followTargetSymlink ? AT_SYMLINK_FOLLOW : AT_SYMLINK_NOFOLLOW ) != 0 {
      throw POSIXErrno(fn: "setTimes")
    }
  }

  /*
  /// Sets the access and modification timestamps of the file at this path.
  ///
  /// Passes `nil` for either parameter to leave that timestamp unchanged.  The symlink
  /// itself is updated (`AT_SYMLINK_NOFOLLOW`) rather than its target.
  ///
  /// - Parameters:
  ///   - modified: The new modification time, or `nil` to omit.
  ///   - accessed: The new access time, or `nil` to omit.
  /// - Throws: ``POSIXErrno`` if `utimensat(2)` fails.
  func setTimes(modified: timespec? = nil, accessed: timespec? = nil, followTargetSymlink: Bool = false) throws(POSIXErrno) {
    let omit = timespec(tv_sec: 0, tv_nsec: Int(Darwin.UTIME_OMIT))
    var times : (timespec, timespec) = ( accessed ?? omit, modified ?? omit)
    if utimensat(AT_FDCWD, self.string, &times.0, followTargetSymlink ? AT_SYMLINK_FOLLOW : AT_SYMLINK_NOFOLLOW ) != 0 {
      throw POSIXErrno(fn: "setTimes")
    }
  }
*/
  
  /// Resolves this path to its canonical absolute path by calling `realpath(3)`.
  ///
  /// - Returns: The resolved canonical ``FilePath``.
  /// - Throws: ``POSIXErrno`` if `realpath(3)` fails.
  func realpath() throws(POSIXErrno) -> FilePath {
    let (r,e) : (String?, POSIXErrno?) = withUnsafeTemporaryAllocation(byteCount: Int(PATH_MAX), alignment: 1) {
      if let x = Darwin.realpath(self.string, $0.baseAddress) {
        return (String(cString: x), nil)
      }
      return (nil, POSIXErrno(fn: "realpath"))
    }
    if let r { return FilePath(r) }
    else { throw e! }
  }

  /// Recursively removes this path and all of its contents.
  ///
  /// For regular files, symbolic links, and other non-directory types, calls `unlink(2)`.
  /// For directories, recursively removes children then calls `rmdir(2)`.
  ///
  /// - Throws: ``POSIXErrno`` if any removal step fails.
  func removeTree() throws(POSIXErrno) {
      guard let st = try? self.stat(followTargetSymlink: false) else {
        return
      }
      let isdir = st.type == .directory

    if isdir {
      let j = try self.listDirectory()
      for i in j {
        try self.appending(i).removeTree()
      }
      if rmdir(self.string) != 0 {
        throw POSIXErrno(fn: "rmdir")
      }
    } else {
      if unlink(self.string) != 0 {
        throw POSIXErrno(fn: "unlink")
      }
    }
  }

  /// The last path component, following the same semantics as POSIX `basename(3)`.
  ///
  /// - An empty path returns `"."`.
  /// - A path of all slashes returns `"/"`.
  /// - Trailing slashes are stripped before extracting the component.
  var basename : String {
    if self.string.isEmpty {
      return "."
    }

    var ppath = Substring(self.string)

    while ppath.last == "/" {
      ppath = ppath.dropLast()
    }

    if ppath.isEmpty {
      return "/"
    }

    var res = Substring("")
    while !ppath.isEmpty && ppath.last != "/" {
      res.insert(ppath.last!, at: ppath.startIndex)
      ppath = ppath.dropLast()
    }

    return String(res)
  }


  /// The directory portion of this path, following the same semantics as POSIX `dirname(3)`.
  ///
  /// Uses `dirname_r(3)` when available; falls back to ``removingLastComponent()``.
  var dirname : FilePath {
    withUnsafeTemporaryAllocation(byteCount: MAXPATHLEN+1, alignment: 8) {
      if let d = Darwin.dirname_r(self.string, $0.baseAddress!) {
        return FilePath(platformString: d )
      } else {
        return self.removingLastComponent()
      }
    }
  }


  /// Returns the path of this file relative to `baseDirectory`.
  ///
  /// Uses `".."` components to ascend out of the common prefix, then descends
  /// into the target.  Returns `"."` when the paths are identical.
  ///
  /// - Parameter baseDirectory: The directory to which the result should be relative.
  /// - Returns: A relative path string.
  func relativeTo(_ baseDirectory: FilePath) -> String {
    func components(_ path: String) -> [Substring] {
      path.split(separator: "/", omittingEmptySubsequences: true)
    }

    let base = components(baseDirectory.string)
    let target = components(self.string)
    var common = 0
    while common < min(base.count, target.count),
          base[common] == target[common] {
      common += 1
    }
    let up = Array(repeating: "..", count: base.count - common)
    let down = target[common...].map(String.init)
    let result = up + down
    return result.isEmpty ? "." : result.joined(separator: "/")
  }
  
  func pathconf(_ x : PathconfValue) throws(POSIXErrno) -> Int {
    let r = Darwin.pathconf(self.string, x.rawValue)
    if r == -1 && errno != 0 { throw POSIXErrno(fn: "pathconf") }
    return r
  }
  
  func createFile(withString: String, permissions: FilePermissions? = nil) throws(POSIXErrno) {
    try createFile(withData: Array(withString.utf8), permissions: permissions)
  }
  
  func createFile(withData: [UInt8], permissions: FilePermissions? = nil) throws(POSIXErrno) {
    var k : FileDescriptor
    do {
      k = try FileDescriptor.open(self.string, .readWrite, options: [.create, .truncate], permissions: permissions ?? FilePermissions.ownerReadWriteExecute)
    } catch( let e as Errno) {
      throw POSIXErrno(e)
    } catch {
      throw POSIXErrno(.ioError, reason: error.localizedDescription)
    }
    try k.writeAllBytes(withData)
  }

}

public extension FileDescriptor {
  func pathconf(_ x : PathconfValue) throws(POSIXErrno) -> Int {
    errno = 0
    let r = Darwin.fpathconf(self.rawValue, x.rawValue)
    if r == -1 && errno != 0 { throw POSIXErrno(fn: "pathconf") }
    return r
  }
}

public enum PathconfValue : Int32 {
  case LINK_MAX = 1
  case MAX_CANON
  case MAX_INPUT  
  case NAME_MAX         
  case PATH_MAX         
  case PIPE_BUF         
  case CHOWN_RESTRICTED 
  case NO_TRUNC         
  case VDISABLE         

  case NAME_CHARS_MAX     
  case CASE_SENSITIVE      
  case CASE_PRESERVING     
  case EXTENDED_SECURITY_NP
  case AUTH_OPAQUE_NP      

  case TWO_SYMLINKS
  case ALLOC_SIZE_MIN  // Minimum storage actually allocated
  case ASYNC_IO    // Async I/O [AIO] supported? 
  case FILESIZEBITS   // # of bits to represent file size 
  case PRIO_IO // Priority I/O [PIO] supported? 
  case REC_INCR_XFER_SIZE // Recommended increment for next two 
  case REC_MAX_XFER_SIZE // Recommended max file transfer size 
  case REC_MIN_XFER_SIZE // Recommended min file transfer size 
  case REC_XFER_ALIGN // Recommended buffer alignment 
  case SYMLINK_MAX // Max # of bytes in symlink name 
  case SYNC_IO  // Sync I/O [SIO] supported? 
  case XATTR_SIZE_BITS  // # of bits to represent maximum xattr size 
  case MIN_HOLE_SIZE // Recommended minimum hole size for sparse files 
}

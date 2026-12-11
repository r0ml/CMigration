// Written by Robert "r0ml" Lefkowitz <code@liberally.net> in 2026
//
// This is written to be moved to CMigration (it is here until it is): nothing else in look knows that it is not
// already there.

import CMigration
import Darwin

/// A regular file, mapped into memory (read only) with `mmap(2)`, and unmapped when it is released.
///
/// The contents are not read until they are looked at, and are not copied: a search of a big sorted file (like
/// `look`) reads the few pages that it needs.  The bytes are seen through a `Span` (that can't outlive the call that
/// gets it, so it can't outlive the mapping):
///
/// ```swift
/// let file = try MappedFile(forReading: "/usr/share/dict/words")
/// file.withSpan { bytes in
///   // bytes[i] is the byte at offset i
/// }
/// ```
///
/// What the file holds can change under the mapping (if another process writes to it): the caller sees the changes,
/// or (if the file is made shorter) the process is sent a signal, as with `mmap` in C.
public final class MappedFile : @unchecked Sendable {

  /// The number of bytes in the file (when it was mapped)
  public let count : Int

  private let base : UnsafeMutableRawPointer?

  /// Maps the file that is open for reading.
  ///
  /// - Throws: `EINVAL` if it is not a regular file (as `mmap` of a directory does), or the error of `fstat` or `mmap`.
  public init(descriptor fd : FileDescriptor) throws(Errno) {
    let st = try fd.stat()
    guard st.type == .regular else { throw Errno.invalidArgument }
    let length = Int(st.size)
    if length == 0 {
      // (there is nothing to map)
      count = 0
      base = nil
      return
    }
    guard let p = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd.rawValue, 0), p != MAP_FAILED else {
      throw Errno(rawValue: errno)
    }
    count = length
    base = p
  }

  /// Opens the file, maps it, and closes it (a mapping does not need the file to stay open).
  ///
  /// - Throws: The error of `open`, or those of ``init(descriptor:)``.
  public convenience init(forReading path : String) throws(Errno) {
    let fd : FileDescriptor
    do {
      fd = try FileDescriptor.open(FilePath(path), .readOnly)
    } catch {
      throw (error as? Errno) ?? Errno.ioError
    }
    defer { try? fd.close() }
    try self.init(descriptor: fd)
  }

  deinit {
    if let base { munmap(base, count) }
  }

  /// Calls `body` with the bytes of the file.
  public func withSpan<R, E : Error>(_ body : (Span<UInt8>) throws(E) -> R) throws(E) -> R {
    let buffer = UnsafeBufferPointer(start: base?.assumingMemoryBound(to: UInt8.self), count: count)
    return try withExtendedLifetime(self) { () throws(E) -> R in
      try body(Span(_unsafeElements: buffer))
    }
  }

  /// Calls `body` with the bytes of the file, as a `RawSpan` (for reading things that aren't bytes)
  public func withRawSpan<R, E : Error>(_ body : (RawSpan) throws(E) -> R) throws(E) -> R {
    try withSpan { (bytes : Span<UInt8>) throws(E) -> R in
      try body(bytes.bytes)
    }
  }
}

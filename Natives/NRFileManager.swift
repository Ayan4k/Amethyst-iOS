//
//  NRFileManager.swift
//  Amethyst-iOS
//
//  Own Swift replacement for the NRFileManager category
//  (NSFileManager+NRFileManager.{h,m}, Nikolai Ruhe / NRFoundation).
//  Same selector, same call-site API, same allocated-size semantics:
//
//      var folderSize: UInt64 = 0
//      FileManager.default.nr_getAllocatedSize(
//          &folderSize, ofDirectoryAt: URL(fileURLWithPath: directory),
//          error: nil)
//
//  Call sites (unchanged): LauncherPrefGameDirViewController and
//  LauncherPrefManageJREViewController, both ignoring the result and
//  passing error: nil, so on failure folderSize keeps its initial 0.
//

import Foundation

extension FileManager {

    /// Calculates the accumulated allocated size of a directory on the
    /// volume in bytes: roughly the space that would become available
    /// if the directory were deleted. Crawls the whole hierarchy,
    /// summing only regular files, preferring
    /// totalFileAllocatedSize (metadata + compression + block size)
    /// and falling back to fileAllocatedSize. Symbolic links, directory
    /// metadata and hard links are not accounted for, exactly as the
    /// original.
    ///
    /// On success stores the total in `size` and returns true. On any
    /// error returns false, leaves `size` untouched, and stores the
    /// error in `error` when a pointer is given.
    @discardableResult
    @objc(nr_getAllocatedSize:ofDirectoryAtURL:error:)
    func nr_getAllocatedSize(_ size: UnsafeMutablePointer<UInt64>,
                             ofDirectoryAt directoryURL: URL,
                             error: AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool {
        var accumulatedSize: UInt64 = 0

        // Prefetching these properties during traversal speeds it up.
        let prefetchedProperties: [URLResourceKey] = [
            .isRegularFileKey,
            .fileAllocatedSizeKey,
            .totalFileAllocatedSizeKey,
        ]

        // The error handler simply signals errors to outside code.
        var errorDidOccur = false
        // The original enumerated with the default manager regardless of
        // the receiver; keep that.
        guard let enumerator = FileManager.default.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: prefetchedProperties,
            options: [],
            errorHandler: { _, localError in
                error?.pointee = localError as NSError
                errorDidOccur = true
                return false
            }) else {
            // The original fast-enumerated a nil enumerator as an empty
            // directory and reported success with size 0; keep that.
            size.pointee = 0
            return true
        }

        for case let contentItemURL as URL in enumerator {
            // Bail out on errors from the error handler.
            if errorDidOccur {
                return false
            }

            let values: URLResourceValues
            do {
                values = try contentItemURL.resourceValues(forKeys: Set(prefetchedProperties))
            } catch let localError {
                error?.pointee = localError as NSError
                return false
            }

            // Only sum up sizes of regular files.
            guard values.isRegularFile == true else {
                continue
            }

            // Most comprehensive value first; fall back to the plain
            // allocated size (which should always be available).
            let fileSize = values.totalFileAllocatedSize ?? values.fileAllocatedSize
            assert(fileSize != nil,
                   "huh? NSURLFileAllocatedSizeKey should always return a value")
            // &+ matches the original's unsigned-long-long wraparound.
            accumulatedSize &+= UInt64(fileSize ?? 0)
        }

        // Bail out on errors from the error handler.
        if errorDidOccur {
            return false
        }

        size.pointee = accumulatedSize
        return true
    }
}

// ============================================================
// StoreSeedResolver.swift
// ARO Runtime - Store Seed Resolution (ARO-0073 §6)
// ============================================================
//
// A compiled binary carries its .store seeds inside the executable (the same way
// templates are embedded, ARO-0050), so an application directory does not have to
// ship a separate .store file for the repositories to be populated.
//
// Resolution order mirrors the template service: an on-disk .store file wins,
// because it is the live copy that write-back targets. An embedded seed is used
// only for a repository that no on-disk file backs. Its bytes are materialised
// beside the on-disk store files, so the next run — and any Store/Update/Delete
// that follows — finds a real file to read and write.
//
// A read-only target directory leaves the repository seeded from the embedded copy
// only: the rows are present for the run, but there is no file to write back to,
// exactly as for a read-only .store file.

import Foundation

/// Merges on-disk .store files with the seeds embedded in the binary and
/// materialises embedded seeds to disk, so a repository with no on-disk file still
/// seeds and later mutations have a file to persist to.
enum StoreSeedResolver {

    /// Returns the seed descriptors for every repository.
    ///
    /// - Parameters:
    ///   - onDisk: descriptors discovered from the file system.
    ///   - embedded: the embedded seed table (repository name -> YAML), if any.
    ///   - targetDirectory: where embedded seeds are materialised — the directory
    ///     the on-disk store files were discovered in, so a materialised file sits
    ///     beside the ones the author shipped.
    /// - Returns: the on-disk descriptors plus one per embedded seed that no
    ///   on-disk file backed.
    static func resolve(
        onDisk: [StoreFileDescriptor],
        embedded: [String: String]?,
        targetDirectory: URL
    ) -> [StoreFileDescriptor] {
        // No embedded table (interpreter, or a binary built without seeds): the
        // on-disk files are the whole story.
        guard let embedded, !embedded.isEmpty else { return onDisk }

        let covered = Set(onDisk.map { $0.repositoryName })
        let loader = StoreFileLoader()
        var result = onDisk

        // Sorted so the materialisation order — and therefore the file-creation
        // order in a fresh directory — is deterministic across runs.
        for (repositoryName, yaml) in embedded.sorted(by: { $0.key < $1.key }) {
            // An on-disk file for this repository is the live copy; it wins.
            guard !covered.contains(repositoryName) else { continue }

            // Repository names are derived as "<stem>-repository"; recover the
            // stem to name the materialised file, mirroring StoreFileLoader.
            let stem = String(repositoryName.dropLast("-repository".count))
            let targetURL = targetDirectory.appendingPathComponent("\(stem).store")

            // Best-effort materialisation. A read-only target directory leaves the
            // repository seeded from the embedded copy only; the warning the caller
            // already prints for an unreadable store file covers the rest.
            try? yaml.write(to: targetURL, atomically: true, encoding: .utf8)

            let descriptor: StoreFileDescriptor
            if let parsed = try? loader.parseStoreFile(at: targetURL) {
                // The file is on disk: parse it the same way the discovery path
                // does, so the writability bit reflects the file's real permissions.
                descriptor = parsed
            } else {
                // Materialisation left no readable file (e.g. a read-only target
                // directory): seed from the embedded copy, with nothing to write
                // back to.
                descriptor = StoreFileDescriptor(
                    filePath: targetURL,
                    repositoryName: repositoryName,
                    isWritable: false,
                    entries: loader.parseEntries(yaml)
                )
            }
            result.append(descriptor)
        }
        return result
    }
}
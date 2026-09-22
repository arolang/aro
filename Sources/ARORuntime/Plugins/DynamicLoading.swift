// ============================================================
// DynamicLoading.swift
// ARORuntime — can this process dlopen at all? (GitLab #459)
// ============================================================
//
// A fully static binary cannot load a shared object. Under musl
// there is no libdl to link and no dynamic linker in the process,
// so `dlopen` returns NULL for every path it is given — including
// paths that exist and libraries that are perfectly good.
//
// The message it returns says nothing useful. `NativePluginHost`
// reported it verbatim, which meant a user who built with
// `--target linux-musl` and then installed a plugin got a failure
// that read like a broken plugin: the plugin is fine, the binary
// simply has no loader in it. That is a build-mode decision they
// made several commands ago and have no reason to connect to this.
//
// So the host asks first, and says the real thing.
//
// The contract (ARO-0093):
//   • plugins present at build time  → baked in statically, always
//   • plugins installed afterwards   → need a build that can dlopen
//
// The second half is a genuine limitation of a self-contained
// binary, not an oversight. It is documented rather than papered
// over, because there is nothing to paper over it with.

import Foundation

/// Whether this process can load shared objects at run time.
public enum DynamicLoading {

    /// Cached so a failed plugin load in a loop does not re-probe.
    private static let probe: Bool = {
        #if os(Windows)
        // Windows uses LoadLibrary and is not built fully static today
        // (GitLab #461).
        return true
        #else
        // Opening the running image itself is the cheapest question
        // that means "is there a dynamic linker here". In a fully
        // static binary it fails like everything else; anywhere else
        // it succeeds without loading anything new.
        guard let handle = dlopen(nil, Int32(RTLD_LAZY)) else {
            return false
        }
        dlclose(handle)
        return true
        #endif
    }()

    /// True when `dlopen` can be expected to work.
    public static var isAvailable: Bool { probe }

    /// The explanation to attach when it cannot.
    ///
    /// Names the build mode, because that is the actual cause and the
    /// only thing the user can change.
    public static func unavailableExplanation(pluginName: String) -> String {
        """
        Plugin '\(pluginName)' cannot be loaded: this binary was linked \
        fully static, so it contains no dynamic loader and cannot open a \
        shared library at run time.

        Plugins present in Plugins/ when `aro build` ran are baked into the \
        binary and work normally — this only affects plugins installed \
        afterwards.

        To load plugins at run time, build without full static linking \
        (`aro build --dynamic`, or drop `--target linux-musl`). To keep the \
        static binary, install the plugin before building so it is baked in.
        """
    }
}

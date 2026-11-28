// ============================================================
// BuildOptionsTests.swift
// SOLARO — what `aro build` is asked for (GitLab #763)
// ============================================================

import Testing
import Foundation
@testable import SOLARO

@Suite("Build options", .serialized)
struct BuildOptionsTests {

    @Test func defaultsToAStaticUnoptimisedBuild() {
        let options = BuildOptions()
        // Static is the CLI's own default and the one that matches what
        // people expect of "build me a binary": one file to copy.
        #expect(options.arguments == ["--static"])
    }

    @Test func optimizeIsAppended() {
        let options = BuildOptions(optimize: true, linkage: .static)
        #expect(options.arguments == ["--static", "--optimize"])
    }

    @Test func dynamicLinkingPassesItsOwnFlag() {
        let options = BuildOptions(optimize: false, linkage: .dynamic)
        #expect(options.arguments == ["--dynamic"])
    }

    @Test func theEchoedCommandIsTheOneThatRuns() {
        // The console echo doubles as something the user can paste into
        // a terminal, so it has to be the real invocation.
        let options = BuildOptions(optimize: true, linkage: .dynamic)
        #expect(options.commandLine(projectName: "UserService")
                == "$ aro build UserService --dynamic --optimize")
    }

    @Test func everyLinkageHasAFlagAndADescription() {
        for linkage in BuildLinkage.allCases {
            #expect(linkage.flag == "--\(linkage.rawValue)")
            #expect(!linkage.displayName.isEmpty)
            #expect(!linkage.detail.isEmpty)
        }
    }

    @Test func choicesAreRememberedBetweenBuilds() {
        let defaults = UserDefaults.standard
        let keys: [SolaroPrefs] = [.buildOptimize, .buildLinkage, .buildTarget,
                                   .buildStrip, .buildSize, .buildSign,
                                   .signingIdentity]
        let previous = keys.map { defaults.object(forKey: $0.rawValue) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key.rawValue) }
                else { defaults.removeObject(forKey: key.rawValue) }
            }
        }
        defaults.set("ABCDEF0123", forKey: SolaroPrefs.signingIdentity.rawValue)

        BuildOptions(optimize: true, linkage: .dynamic,
                     target: .linuxMuslX86_64, strip: true, size: true,
                     sign: true).remember()
        // So the second build is one Return press. The signing identity
        // comes from Settings → Signing, not from what the sheet stored.
        #expect(BuildOptions.remembered()
                == BuildOptions(optimize: true, linkage: .dynamic,
                                target: .linuxMuslX86_64, strip: true,
                                size: true, sign: true,
                                signingIdentity: "ABCDEF0123"))
    }

    @Test func afirstBuildRemembersNothingAndDefaultsToNative() {
        let defaults = UserDefaults.standard
        let key = SolaroPrefs.buildTarget.rawValue
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        defaults.removeObject(forKey: key)
        #expect(BuildOptions.remembered().target == .native)
        // A value from a future SOLARO, or a hand-edited plist, is not a
        // reason to build for some other platform.
        defaults.set("windows-msvc", forKey: key)
        #expect(BuildOptions.remembered().target == .native)
    }

    // MARK: - Target (GitLab #454, #615)

    @Test func nativeAddsNoTargetFlag() {
        // The CLI defaults to native; the echoed command stays what a
        // person would have typed.
        #expect(!BuildOptions(target: .native).arguments.contains("--target"))
    }

    @Test func targetsUseTheCLIsOwnSpellings() {
        // A typo here is a refused --target at best.
        #expect(BuildTarget.native.rawValue == "native")
        #expect(BuildTarget.linuxMusl.rawValue == "linux-musl")
        #expect(BuildTarget.linuxMuslX86_64.rawValue == "x86_64-linux-musl")
        #expect(BuildTarget.linuxMuslAarch64.rawValue == "aarch64-linux-musl")
        #expect(BuildOptions(target: .linuxMuslAarch64).arguments
                == ["--static", "--target", "aarch64-linux-musl"])
    }

    @Test func amuslTargetForcesStaticLinking() {
        // The CLI refuses --dynamic with a musl target; the sheet must not
        // be able to produce that command.
        for target in BuildTarget.allCases where target.isMusl {
            let options = BuildOptions(linkage: .dynamic, target: target)
            #expect(options.effectiveLinkage == .static)
            #expect(!options.allowsDynamic)
            #expect(options.arguments.contains("--static"))
            #expect(!options.arguments.contains("--dynamic"))
        }
    }

    @Test func theDynamicChoiceSurvivesAVisitToLinux() {
        // Picking a Linux target and then Native again restores what the
        // user had chosen rather than leaving it overwritten.
        var options = BuildOptions(linkage: .dynamic)
        options.target = .linuxMusl
        #expect(options.arguments.first == "--static")
        options.target = .native
        #expect(options.arguments == ["--dynamic"])
        #expect(options.allowsDynamic)
    }

    @Test func everyTargetHasANameAndADescription() {
        for target in BuildTarget.allCases {
            #expect(!target.displayName.isEmpty)
            #expect(!target.detail.isEmpty)
            #expect(target.isMusl == (target != .native))
        }
        for linkage in BuildLinkage.allCases {
            for target in BuildTarget.allCases {
                #expect(!linkage.detail(for: target).isEmpty)
            }
        }
    }

    // MARK: - Strip, size, sign

    @Test func stripAndSizePassTheirFlags() {
        let options = BuildOptions(optimize: true, linkage: .static,
                                   strip: true, size: true)
        #expect(options.arguments == ["--static", "--optimize", "--size", "--strip"])
    }

    @Test func signingNeedsACertificateFromTheSigningTab() {
        // Wanting to sign is not enough without an identity to sign with.
        #expect(!BuildOptions(sign: true).arguments.contains("--sign"))
        let options = BuildOptions(sign: true, signingIdentity: "0123ABCD")
        #expect(options.arguments == ["--static", "--sign", "0123ABCD"])
    }

    @Test func linuxBinariesAreNotCodesigned() {
        // The CLI skips codesign for a musl target, so the command line
        // must not claim it.
        let options = BuildOptions(target: .linuxMusl, sign: true,
                                   signingIdentity: "0123ABCD")
        #expect(!options.willSign)
        #expect(!options.arguments.contains("--sign"))
    }

    @Test func theFullCommandIsPasteable() {
        let options = BuildOptions(optimize: true, linkage: .dynamic,
                                   target: .linuxMuslX86_64, strip: true)
        #expect(options.commandLine(projectName: "UserService")
                == "$ aro build UserService --static --target x86_64-linux-musl --optimize --strip")
        // A folder name with a space would paste as two arguments.
        #expect(BuildOptions().commandLine(projectName: "My App")
                == "$ aro build 'My App' --static")
        #expect(ShellQuoting.quote("it's") == "'it'\\''s'")
    }

    @Test func checkToolchainAlwaysNamesTheTarget() {
        #expect(BuildOptions().checkToolchainArguments(projectPath: "/p/App")
                == ["build", "--check-toolchain", "--target", "native", "/p/App"])
        #expect(BuildOptions(target: .linuxMuslAarch64)
                    .checkToolchainArguments(projectPath: "/p/App")
                == ["build", "--check-toolchain", "--target", "aarch64-linux-musl", "/p/App"])
    }

    @Test func buildAndCheckDoNotTailAnEventStream() {
        // Neither runs the program, so there is nothing to light up on
        // the canvas and no stale record to reopen.
        #expect(!ConsoleProcess.Mode.build(BuildOptions()).producesEvents)
        #expect(!ConsoleProcess.Mode.check.producesEvents)
        #expect(ConsoleProcess.Mode.run.producesEvents)
        #expect(ConsoleProcess.Mode.debug.producesEvents)
        #expect(ConsoleProcess.Mode.test(filter: nil).producesEvents)
    }
}

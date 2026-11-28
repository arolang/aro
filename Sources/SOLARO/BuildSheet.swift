// ============================================================
// BuildSheet.swift
// SOLARO — ask what kind of binary, then build it (#763)
// ============================================================
//
// One control per choice `aro build` takes that a person actually makes
// per build: the target, the linkage, and the optimise / size / strip /
// sign switches. Everything else it takes is derived.
//
// The target decides what the rest can mean. A fully static Linux
// target (GitLab #454) has one link mode, so Dynamic is disabled with
// the reason rather than offered and refused by the CLI; and it needs a
// toolchain this Mac may not have, so the sheet can ask `aro build
// --check-toolchain` (GitLab #609) and show its answer before Build is
// pressed. For a Linux target the check runs on its own when the target
// is picked — that is where pieces are most often missing — and for
// Native it is one click away.
//
// The choices are remembered, so the second build is one Return press.

import SwiftUI

struct BuildSheet: View {
    let project: Project
    /// Called with the chosen options when the user confirms.
    let onBuild: (BuildOptions) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var options = BuildOptions.remembered()

    // MARK: Toolchain check state

    private enum CheckState: Equatable {
        case idle
        case running
        case done(ToolchainCheckRunner.Outcome)
    }

    /// What `.task(id:)` restarts on: a new target, or a click on
    /// Check Toolchain. Either cancels a check still in flight, whose
    /// answer would be about the wrong target or already superseded.
    private struct CheckTrigger: Equatable {
        var target: BuildTarget
        var request: Int
    }

    @State private var checkState: CheckState = .idle
    @State private var checkRequest = 0
    @State private var handledRequest = 0

    private var projectName: String { project.displayName }

    var body: some View {
        VStack(alignment: .leading, spacing: SolaroSpace.m) {
            Text("Build \(projectName)")
                .font(SolaroFont.toolbarTitle)

            targetSection
            linkageSection
            outputSection

            Divider()

            toolchainSection

            Divider()

            // The command, so the user can run the same thing in a
            // terminal or put it in a script. This is also what the
            // console echoes when the build starts.
            Text(options.commandLine(projectName: projectName))
                .font(SolaroFont.monoCaption)
                .foregroundStyle(SolaroColor.textSecondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Build") {
                    options.remember()
                    onBuild(options)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(SolaroSpace.l)
        .frame(width: 500)
        .task(id: CheckTrigger(target: options.target, request: checkRequest)) {
            await respondToCheckTrigger()
        }
    }

    // MARK: - Sections

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: SolaroSpace.xs) {
            Picker("Target", selection: $options.target) {
                ForEach(BuildTarget.allCases) { target in
                    Text(target.displayName).tag(target)
                }
            }
            caption(options.target.detail)
        }
    }

    private var linkageSection: some View {
        VStack(alignment: .leading, spacing: SolaroSpace.xs) {
            // Shows the linkage that will be passed, and writes the
            // user's choice. Under a musl target the two differ: the
            // picker reads Static and cannot be changed, and the stored
            // choice survives for when the target goes back to Native.
            Picker("Linking", selection: Binding(
                get: { options.effectiveLinkage },
                set: { options.linkage = $0 }
            )) {
                ForEach(BuildLinkage.allCases) { linkage in
                    Text(linkage.displayName).tag(linkage)
                }
            }
            .pickerStyle(.radioGroup)
            .disabled(!options.allowsDynamic)
            caption(options.effectiveLinkage.detail(for: options.target))
            if !options.allowsDynamic {
                caption(BuildLinkage.muslRefusesDynamic)
            }
        }
    }

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: SolaroSpace.xs) {
            Toggle("Optimize", isOn: $options.optimize)
            caption("Slower to build, faster to run. What a release binary wants.")

            Toggle("Optimize for size", isOn: $options.size)
            caption("Prefer a smaller binary over a faster one.")

            Toggle("Strip symbols", isOn: $options.strip)
            caption("Drops the symbol table. Crash backtraces lose function names; the binary loses most of its weight.")

            Toggle("Sign", isOn: $options.sign)
                .disabled(options.signingIdentity.isEmpty || options.target.isMusl)
            caption(signingCaption)
        }
    }

    /// Why Sign is (or is not) available, and with what. The identity
    /// is the certificate picked under Settings → Signing (GitLab #268);
    /// its SHA-1 is shortened here because the full forty characters
    /// say nothing a person can check at a glance — the command line
    /// below carries the whole value.
    private var signingCaption: String {
        if options.target.isMusl {
            return "Linux binaries are not codesigned."
        }
        if options.signingIdentity.isEmpty {
            return "Choose a certificate in Settings → Signing to sign builds."
        }
        let short = options.signingIdentity.prefix(8)
        return "With certificate \(short)… from Settings → Signing, hardened runtime included."
    }

    // MARK: - Toolchain check

    private var toolchainSection: some View {
        VStack(alignment: .leading, spacing: SolaroSpace.s) {
            HStack(spacing: SolaroSpace.s) {
                Button("Check Toolchain") { checkRequest += 1 }
                    .disabled(checkState == .running)
                if checkState == .running {
                    ProgressView().controlSize(.small)
                    caption("Checking…")
                } else if case .done(.report(let report)) = checkState {
                    Text(summary(of: report))
                        .font(SolaroFont.caption)
                        .foregroundStyle(report.isReady
                                         ? SolaroColor.stateOK
                                         : SolaroColor.stateError)
                }
                Spacer()
            }

            switch checkState {
            case .idle, .running:
                EmptyView()
            case .done(.failed(let message)):
                Text(message)
                    .font(SolaroFont.caption)
                    .foregroundStyle(SolaroColor.stateWarn)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            case .done(.report(let report)):
                VStack(alignment: .leading, spacing: SolaroSpace.xs) {
                    ForEach(report.items) { item in
                        toolchainRow(item)
                    }
                }
            }
        }
    }

    private func toolchainRow(_ item: ToolchainReport.Item) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: SolaroSpace.s) {
            Image(systemName: symbol(for: item.status))
                .foregroundStyle(color(for: item.status))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(SolaroFont.caption)
                    .foregroundStyle(SolaroColor.textPrimary)
                // The path, or the command that fixes it — selectable,
                // because the fix is meant to be pasted into a terminal.
                Text(item.detail)
                    .font(SolaroFont.monoCaption)
                    .foregroundStyle(item.status == .found
                                     ? SolaroColor.textTertiary
                                     : SolaroColor.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func summary(of report: ToolchainReport) -> String {
        let target = report.target ?? options.target.rawValue
        if report.isReady { return "Ready to build for \(target)." }
        let n = report.missingCount
        return "\(n) required piece\(n == 1 ? "" : "s") missing for \(target)."
    }

    private func symbol(for status: ToolchainReport.Item.Status) -> String {
        switch status {
        case .found:           return "checkmark.circle.fill"
        case .missing:         return "xmark.circle.fill"
        case .optionalMissing: return "exclamationmark.triangle.fill"
        }
    }

    private func color(for status: ToolchainReport.Item.Status) -> Color {
        switch status {
        case .found:           return SolaroColor.stateOK
        case .missing:         return SolaroColor.stateError
        case .optionalMissing: return SolaroColor.stateWarn
        }
    }

    /// Runs on appear, on every target change, and on every click.
    ///
    /// A click runs the check at once. A target change clears the old
    /// report — it described another target — and, for a Linux target,
    /// runs a fresh check after a short pause, so arrowing through the
    /// picker does not start a process per row passed. The process runs
    /// on a background thread; a cancelled task's answer is dropped.
    private func respondToCheckTrigger() async {
        let clicked = checkRequest != handledRequest
        handledRequest = checkRequest
        if !clicked {
            checkState = .idle
            guard options.target.isMusl else { return }
            try? await Task.sleep(for: .milliseconds(400))
            if Task.isCancelled { return }
        }
        checkState = .running
        let outcome = await ToolchainCheckRunner.check(project: project, options: options)
        if Task.isCancelled { return }
        checkState = .done(outcome)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(SolaroFont.caption)
            .foregroundStyle(SolaroColor.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

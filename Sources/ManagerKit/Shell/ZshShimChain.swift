import Foundation

/// Composes Manager's two zsh startup shims into one chain, since zsh honours one ZDOTDIR.
///
/// - The model picker's shim (`ShellIntegration`) runs first. Its `.zshenv` sets ZDOTDIR to
///   `$MANAGER_USER_ZDOTDIR`, defines `claude()`, and sources `$ZDOTDIR/.zshenv`.
/// - Pointing `MANAGER_USER_ZDOTDIR` at the prompt-editing shim makes that "user" directory
///   the prompt shim. The prompt shim then sources the real user's files (from
///   `origZDOTDIRKey`, or $HOME), adds its line-editor hooks, and restores ZDOTDIR before the
///   first prompt.
///
/// So zsh runs: model `.zshenv` → prompt shim → the user's own startup files → ZDOTDIR restored.
/// With only one shim active, that shim gets ZDOTDIR directly.
public enum ZshShimChain {
    /// Read by the prompt shim: the user's real ZDOTDIR ("" = unset, i.e. $HOME).
    public static let origZDOTDIRKey = "MANAGER_ORIG_ZDOTDIR"

    /// - Parameters:
    ///   - session: the per-terminal env layer so far (the model picker's, possibly empty).
    ///   - promptShim: the prompt-editing shim directory, or nil when it doesn't apply.
    ///   - userZDOTDIR: the ZDOTDIR the shell would otherwise have had.
    public static func compose(session: [String: String?], promptShim: String?,
                               userZDOTDIR: String?) -> [String: String?] {
        guard let promptShim, !promptShim.isEmpty else { return session }
        var out = session
        // Never treat a Manager shim as the user's own directory (e.g. Manager launched from
        // one of its own terminals before ZDOTDIR was restored).
        func real(_ dir: String?) -> String {
            guard let dir, !dir.isEmpty, dir != promptShim, dir != (session["ZDOTDIR"] ?? nil) else { return "" }
            return dir
        }
        if let modelShim = session["ZDOTDIR"] ?? nil, !modelShim.isEmpty {
            // The model shim decided the user's dir (nil = unset); hand that to the prompt shim.
            out[origZDOTDIRKey] = real(session[ShellIntegration.userZDOTDIRKey] ?? nil)
            out[ShellIntegration.userZDOTDIRKey] = promptShim
        } else {
            out["ZDOTDIR"] = promptShim
            out[origZDOTDIRKey] = real(userZDOTDIR)
        }
        return out
    }
}

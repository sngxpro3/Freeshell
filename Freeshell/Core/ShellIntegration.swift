import Foundation

/// Shell 集成（OSC 133 命令标记 + OSC 7 目录上报）。
/// 安装必须经 App 内确认后才把命令发往服务器；命令幂等（标记行防重复追加），
/// 只追加到 ~/.bashrc 与 ~/.zshrc，不改其他文件。
enum ShellIntegration {
    static let marker = "# freeshell-shell-integration"

    /// 追加到 shell 配置的钩子脚本（bash/zsh 通用子集）。
    static let hookScript = """
    \(marker)
    __freeshell_osc7() { printf '\\033]7;file://%s%s\\007' "$(hostname)" "$PWD"; }
    __freeshell_precmd() { local __fs_exit=$?; printf '\\033]133;D;%s\\007' "$__fs_exit"; __freeshell_osc7; printf '\\033]133;A\\007'; }
    __freeshell_preexec() { printf '\\033]133;C\\007'; }
    if [ -n "$ZSH_VERSION" ]; then
      autoload -Uz add-zsh-hook 2>/dev/null
      add-zsh-hook precmd __freeshell_precmd 2>/dev/null
      add-zsh-hook preexec __freeshell_preexec 2>/dev/null
    elif [ -n "$BASH_VERSION" ]; then
      PROMPT_COMMAND="__freeshell_precmd${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
      trap '__freeshell_preexec' DEBUG
    fi
    """

    /// 一条命令完成安装并在当前 shell 立即生效；已安装则跳过追加。
    static var installCommand: String {
        let quoted = TerminalSession.shellQuoted(hookScript)
        return """
        for __fs_rc in ~/.bashrc ~/.zshrc; do \
        if [ -f "$__fs_rc" ] && ! grep -q 'freeshell-shell-integration' "$__fs_rc"; then \
        printf '%s\\n' \(quoted) >> "$__fs_rc"; fi; done; \
        eval \(quoted); echo '[Freeshell] shell integration installed'
        """ + "\n"
    }
}

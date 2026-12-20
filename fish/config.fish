source /usr/share/cachyos-fish-config/cachyos-config.fish

# overwrite greeting in fastfetch
# uncomment to remove greeting
#function fish_greeting
    # smth smth
#end

# -----------------
# Aliases
alias ll='ls -lh'
alias la='ls -lha'
alias l='ls'
alias please='sudo'
alias fucking='sudo'
alias x='exit'
alias push='git push origin main'
alias w='whereis'
alias sdn='poweroff'
alias zzz='poweroff'
# ff: fastfetch with one extra space after the box, so the output keeps
# its spacing when the prefix proxy adds the left bar.
function ff
    fastfetch --separator '   ' --logo-width 43
end
alias cpy='xclip -selection clipboard'
# alias gpu='__NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia '
alias cat='bat'
alias pdfdiff='diffpdf'
# -----------------

# --------- to compress pdf
alias compress_pdf='gs -sDEVICE=pdfwrite -dCompatibilityLevel=1.4 -dPDFSETTINGS=/ebook -dNOPAUSE -dBATCH -sOutputFile='


# Misc
alias ..='cd ..'
alias ...='cd ../..'

# Package management
alias install='sudo pacman -S'
alias reinstall='sudo pacman -S --overwrite "*"'
alias uu='sudo pacman -Syu && shelly -U && cachy-update'

# to abrupt active update commands
alias cc='rm -f /tmp/arch-update.lock && sudo rm -f /var/lib/pacman/db.lck'

# Git
alias push='git push origin main'


# ----------- customized fish prompt
set -g fish_transient_prompt 1
function fish_prompt
    printf '\e]133;A\a'
    set -l last_status $status
    set -l duration ""
    if test $CMD_DURATION -gt 1000
        set duration (math -s0 $CMD_DURATION / 1000)"s"
    end
    set -l bar_colors blue green cyan magenta yellow red
    set -l bar_idx (random 1 (count $bar_colors))
    set -l bar_color $bar_colors[$bar_idx]
    printf '\e]999;BAR=%s\a' $bar_color
    set_color green
    echo -n (whoami)
    set_color brblack
    echo -n " @ "
    set_color cyan
    echo -n (pwd | sed "s|$HOME|~|")
    set -l git_branch (fish_git_prompt "%s" 2>/dev/null)
    if test -n "$git_branch"
        set_color magenta
        echo -n " ·  "
        echo -n $git_branch
    end
    if test -n "$duration"
        set_color yellow
        echo -n "  $duration"
    end
    if test $last_status -ne 0
        set_color red
        echo -n " ✗"
    end
    set_color normal
    echo ""
    set -l marker "❯"
    if contains -- --final-rendering $argv
        set marker "⌵"
    end
    set_color brwhite --bold
    echo -n "$marker "
    set_color normal
    printf '\e]133;B\a'
end

function fish_preexec --on-event fish_preexec
    printf '\e]133;C\a'
end

function fish_postexec --on-event fish_postexec
    printf '\e]133;D;%s\a' $status
end

# nvim configs
alias vim='nvim'
alias vi='nvim'
alias nv='nvim'
export EDITOR="nvim"
export VISUAL="nvim"
# to make it work: sudo mkdir -p /root/.config && sudo ln -s ~/.config/nvim /root/.config/nvim

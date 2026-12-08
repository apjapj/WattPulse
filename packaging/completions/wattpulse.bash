#!/usr/bin/env bash
# shellcheck disable=SC2207
# COMPREPLY is filled from command output, which is what compgen is for.

# WattPulse shell completion.
#
# Loaded by bash (complete -F _wattpulse wattpulse) and by zsh through
# compinit's bashcompinit. Offers the options the tool actually has, the sink names
# found on disk, and the reader names, so a new sink is completable the moment it
# is dropped in.

_wattpulse() {
    local cur prev
    if declare -F _init_completion >/dev/null 2>&1; then
        _init_completion -n : || return
    else
        COMPREPLY=()
        cur=${COMP_WORDS[COMP_CWORD]}
        prev=${COMP_WORDS[COMP_CWORD-1]}
    fi

    local opts='
        -h --help -v --version
        -c --config -i --interval
        -t --timer -s --stress --stress-secs --once
        --no-journal --no-dim
        -l --log-file -o --report --jsonl --metrics
        --history --track-charge --no-history --report-history --days
        --tag --compare --list-tags
        --explain --probe --test-sink --doctor --selftest -j --json
        --plugins --plugin-dir --no-plugins --list-plugins
        --quiet --no-color
        --cost --watts --hours --year-days --price --efficiency
    '

    case "$prev" in
        --config|-c)
            COMPREPLY=( $(compgen -f -- "$cur") )
            return
            ;;
        --plugin-dir)
            COMPREPLY=( $(compgen -d -- "$cur") )
            return
            ;;
        --plugins)
            # Sinks found on disk, with the extension trimmed, which is how the
            # tool is asked for them.
            local dir script
            for dir in ./plugins "$HOME/.config/wattpulse/plugins" "${WATTPULSE_PLUGIN_DIR:-}"; do
                [[ -n $dir && -d $dir ]] || continue
                for script in "$dir"/*; do
                    [[ -f $script && -x $script ]] || continue
                    script=${script##*/}
                    COMPREPLY+=( "${script%.sh}" )
                done
            done
            COMPREPLY=( $(printf '%s\n' "${COMPREPLY[@]}" | sort -u | grep -- "$cur") )
            return
            ;;
        --test-sink)
            local dir script
            for dir in ./plugins "$HOME/.config/wattpulse/plugins" "${WATTPULSE_PLUGIN_DIR:-}"; do
                [[ -n $dir && -d $dir ]] || continue
                for script in "$dir"/*; do
                    [[ -f $script && -x $script ]] || continue
                    script=${script##*/}
                    COMPREPLY+=( "${script%.sh}" )
                done
            done
            COMPREPLY=( $(printf '%s\n' "${COMPREPLY[@]}" | sort -u | grep -- "$cur") )
            return
            ;;
        -o|--report|--jsonl|--metrics)
            COMPREPLY=( $(compgen -f -- "$cur") )
            return
            ;;
        -i|--interval|-t|--timer|--days|--stress-secs|--watts|--hours|--year-days|--price|--efficiency)
            return
            ;;
    esac

    COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
}

# zsh, when this file is sourced rather than used as a bash completion
if [[ -n ${ZSH_VERSION:-} ]]; then
    autoload -U +X bashcompinit && bashcompinit
    autoload -U compinit && compinit
fi

complete -F _wattpulse wattpulse 2>/dev/null
complete -F _wattpulse wattpulse.sh 2>/dev/null
complete -F _wattpulse ./wattpulse.sh 2>/dev/null
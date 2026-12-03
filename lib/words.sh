# shellcheck shell=bash
#
# lib/words.sh — what a command is called: its words after a
# leading `env`, and its label (docs/design.md, "Observability"). The label is what the
# journal, tickets and --status carry, never the full command line, which can
# hold secrets in assignments, flags and URLs.

# Guarded as config.sh's constants are, so a second source does not fail.
if [[ $(declare -p SUBCOMMAND_PATTERN 2>/dev/null) != 'declare -r'* ]]; then
    # A second word kept in the label as a subcommand: `npm run`, `make test`.
    readonly SUBCOMMAND_PATTERN='^[a-z][a-z0-9:_-]{0,19}$'
fi

# path_basename VARIABLE PATH — sets VARIABLE to PATH's last component, with
# any trailing slashes dropped first (`tests/` is `tests`; `/` stays `/`).
path_basename() {
    local variable_name=$1 path_text=$2
    local trimmed_path=$path_text
    while [[ $trimmed_path == ?*/ ]]; do
        trimmed_path=${trimmed_path%/}
    done
    [[ $trimmed_path == / ]] || trimmed_path=${trimmed_path##*/}
    printf -v "$variable_name" '%s' "$trimmed_path"
}

# command_words ARGV... — sets the array COMMAND_WORDS to ARGV less a leading
# `env` (by basename), its options and its NAME=value assignments. `-u` and
# `-C` (and `--unset`, `--chdir`) take the word after them along; inside a
# cluster such as `-iu`, the rest of the word is their argument when there is
# one. After `-S` (`--split-string`) the words are a string env splits itself,
# so COMMAND_WORDS is just `env`, as it is when nothing follows the
# assignments. Like env, a word holding `=` before the command is an
# assignment. Prints nothing; returns 0.
command_words() {
    COMMAND_WORDS=("$@")
    (( $# > 0 )) || return 0
    local first_word_name
    path_basename first_word_name "$1"
    [[ $first_word_name == env ]] || return 0

    local -a argument_words=("$@")
    local word_index=1 options_ended=0 word option_letters option_letter letter_index
    while (( word_index < ${#argument_words[@]} )); do
        word=${argument_words[word_index]}
        if (( ! options_ended )) && [[ $word == -- ]]; then
            options_ended=1
        elif (( ! options_ended )) && [[ $word == --* ]]; then
            case $word in
                --split-string|--split-string=*) COMMAND_WORDS=(env); return 0 ;;
                --unset|--chdir) word_index=$(( word_index + 1 )) ;;   # their argument is the next word
            esac
        elif (( ! options_ended )) && [[ $word == -* ]]; then
            option_letters=${word#-}
            for (( letter_index = 0; letter_index < ${#option_letters}; letter_index++ )); do
                option_letter=${option_letters:letter_index:1}
                case $option_letter in
                    S) COMMAND_WORDS=(env); return 0 ;;
                    u|C)
                        # Last in its cluster, its argument is the next word;
                        # otherwise it is the rest of this one.
                        (( letter_index == ${#option_letters} - 1 )) && word_index=$(( word_index + 1 ))
                        break
                        ;;
                esac
            done
        elif [[ $word != *=* ]]; then
            break
        fi
        word_index=$(( word_index + 1 ))
    done
    COMMAND_WORDS=("${argument_words[@]:word_index}")
    (( ${#COMMAND_WORDS[@]} > 0 )) || COMMAND_WORDS=(env)
    return 0
}

# command_label ARGV... — prints the label of the command ARGV: the basename of
# its first word (after command_words), plus its second word when that is a
# subcommand (SUBCOMMAND_PATTERN) or, failing that, the basename of the second
# word when it names an existing file. A caller with --label text passes that
# through unchanged instead. Returns 0.
command_label() {
    command_words "$@"
    local label_text second_word second_word_name
    path_basename label_text "${COMMAND_WORDS[0]-}"
    if (( ${#COMMAND_WORDS[@]} > 1 )); then
        second_word=${COMMAND_WORDS[1]}
        if [[ $second_word =~ $SUBCOMMAND_PATTERN ]]; then
            label_text+=" $second_word"
        elif [[ -e $second_word ]]; then
            path_basename second_word_name "$second_word"
            label_text+=" $second_word_name"
        fi
    fi
    printf '%s\n' "$label_text"
}

# shellcheck shell=bash
#
# lib/words.sh — what a command is called: its words after a
# leading `env`, and its label (docs/design.md, "Observability"). The label is what the
# journal, tickets and --status carry, never the full command line, which can
# hold secrets in assignments, flags and URLs.
#
# The label looks past the programs that only start another: `env`, `timeout`,
# `systemd-run`, `bash` or `sh`, and `python -m`. Every option of theirs that is
# met must be known, with or without an argument: the argument of an unknown one
# would be taken for the command. One that is not known, or anything else that
# cannot be told for certain, ends the search, and the label is the wrapper's
# own name. A short label is a nuisance; a wrong word in it can be a secret.
# A command's need is looked up by command_words alone (needs.sh), which skips
# only `env`: what the label sees through changes no admission.

# Guarded as config.sh's constants are, so a second source does not fail.
if [[ $(declare -p SUBCOMMAND_PATTERN 2>/dev/null) != 'declare -r'* ]]; then
    # A second word kept in the label as a subcommand: `npm run`, `make test`.
    # No digit, since a token or a generated password nearly always holds one,
    # and no colon, since `user:password` does.
    readonly SUBCOMMAND_PATTERN='^[a-z][a-z_-]{0,19}$'
    # Programs whose second word is text, never a subcommand.
    readonly TEXT_PROGRAMS=' echo printf '
    # What a program's name or path is made of, read whole: the last part of a
    # piece of a command line or of a URL can look like a name.
    readonly PROGRAM_WORD_PATTERN='^[A-Za-z0-9_./~][A-Za-z0-9_./~+-]*$'
    # The label of a command whose first word is no program's name.
    readonly UNNAMED_COMMAND_LABEL=command

    readonly PYTHON_NAME_PATTERN='^python[0-9.]*$'
    readonly PYTHON_MODULE_PATTERN='^[A-Za-z_][A-Za-z0-9_.]*$'
    # A script named in the label though no such file is there: it is named from
    # a directory the command changes to first.
    readonly SCRIPT_NAME_PATTERN='^[A-Za-z0-9_][A-Za-z0-9_.-]*\.(sh|bash|py)$'
    readonly TIMEOUT_DURATION_PATTERN='^[0-9]*\.?[0-9]+[smhd]?$'

    # Each wrapper's options, as read_options takes them: letters, then long
    # names, of those that take no argument and of those that take one.
    readonly ENV_FLAG_LETTERS=i0v ENV_VALUE_LETTERS=uCaf
    readonly ENV_LONG_FLAGS=' ignore-environment null debug block-signal default-signal ignore-signal '
    # Their argument is optional, and then in the same word: `--ignore-signal=PIPE`.
    readonly ENV_SIGNAL_OPTION_PATTERN='^--(block|default|ignore)-signal=[A-Za-z0-9,+-]*$'
    readonly ENV_LONG_VALUES=' unset chdir argv0 file '
    readonly TIMEOUT_FLAG_LETTERS=fpv TIMEOUT_VALUE_LETTERS=ks
    readonly TIMEOUT_LONG_FLAGS=' foreground preserve-status verbose '
    readonly TIMEOUT_LONG_VALUES=' kill-after signal '
    readonly SYSTEMD_RUN_FLAG_LETTERS=rdRtTPqvG SYSTEMD_RUN_VALUE_LETTERS=HMCupE
    readonly SYSTEMD_RUN_LONG_FLAGS=' no-ask-password user system scope slice-inherit no-block
 remain-after-exit wait send-sighup same-dir same-root-dir pty pty-late pipe quiet verbose collect
 ignore-failure no-pager on-timezone-change on-clock-change '
    readonly SYSTEMD_RUN_LONG_VALUES=' host machine capsule unit property description slice
 expand-environment service-type uid gid nice working-directory root-directory setenv json job-mode
 background path-property socket-property timer-property on-active on-boot on-startup on-unit-active
 on-unit-inactive on-calendar '
    readonly SHELL_FLAG_LETTERS=abefhiklmnprstuvxBCDEHPTc SHELL_VALUE_LETTERS=oO
    readonly SHELL_LONG_FLAGS=' login noediting noprofile norc posix restricted verbose '
    readonly SHELL_LONG_VALUES=' init-file rcfile '
    readonly PYTHON_FLAG_LETTERS=bBdEiIOPqRsSuvx PYTHON_VALUE_LETTERS=WX PYTHON_FINAL_LETTERS=cm
    readonly PYTHON_LONG_VALUES=' check-hash-based-pycs '

    # Reading the string of `bash -c` (read_shell_string_command). A plain word
    # is made only of characters that mean themselves to a shell.
    # No more of it is read than this: a string can be a whole script, and the
    # call has no ticket yet while its label is made.
    readonly MAX_SHELL_STRING_CHARS=1000
    readonly PLAIN_SHELL_WORD_PATTERN='^[A-Za-z0-9_./:=@%+,~-]+'
    readonly SHELL_BLANKS_PATTERN='^[[:blank:]]+'
    readonly SHELL_SEPARATORS_PATTERN=$'^[;&|\n]+'
    readonly SHELL_ASSIGNMENT_PATTERN='^[A-Za-z_][A-Za-z0-9_]*\+?='
    # Commands that only prepare the one the string is for.
    readonly SHELL_SETUP_COMMANDS=' cd pushd popd set shopt export declare readonly unset source . ulimit umask
 trap command test mkdir rm sleep : true echo exit '
    readonly SHELL_RESERVED_WORDS=' if then elif else fi for while until do done case esac in select function time coproc '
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

# read_options FLAG_LETTERS VALUE_LETTERS FINAL_LETTERS LONG_FLAGS LONG_VALUES WORD...
# — reads the options at the front of WORD..., up to `--` or the first word that
# is not one. VALUE_LETTERS and LONG_VALUES take an argument: the rest of their
# word, or the next word. An option of FINAL_LETTERS does too, and ends the
# options. Sets OPTION_WORD_COUNT to how many words the options take, which is
# more than there are when an argument is missing; OPTION_LETTERS_SEEN to the
# letters of FLAG_LETTERS met; and FINAL_OPTION_LETTER and FINAL_OPTION_VALUE,
# empty when there was none. Returns 1 at an option it does not know.
read_options() {
    local flag_letters=$1 value_letters=$2 final_letters=$3 long_flags=$4 long_values=$5
    shift 5
    local -a option_words=("$@")
    local word long_name letter letter_index
    OPTION_WORD_COUNT=0 OPTION_LETTERS_SEEN='' FINAL_OPTION_LETTER='' FINAL_OPTION_VALUE=''
    while (( OPTION_WORD_COUNT < ${#option_words[@]} )); do
        word=${option_words[OPTION_WORD_COUNT]}
        [[ $word == -?* ]] || return 0
        OPTION_WORD_COUNT=$(( OPTION_WORD_COUNT + 1 ))
        [[ $word == -- ]] && return 0
        if [[ $word == --* ]]; then
            long_name=${word#--}
            [[ -n ${long_name%%=*} ]] || return 1
            if [[ $long_values =~ [[:space:]]"${long_name%%=*}"[[:space:]] ]]; then
                [[ $long_name == *=* ]] || OPTION_WORD_COUNT=$(( OPTION_WORD_COUNT + 1 ))
            elif [[ ! $long_flags =~ [[:space:]]"$long_name"[[:space:]] ]]; then
                return 1
            fi
            continue
        fi
        for (( letter_index = 1; letter_index < ${#word}; letter_index++ )); do
            letter=${word:letter_index:1}
            if [[ $flag_letters == *"$letter"* ]]; then
                OPTION_LETTERS_SEEN+=$letter
                continue
            fi
            [[ $value_letters$final_letters == *"$letter"* ]] || return 1
            local option_value=${word:letter_index+1}
            if [[ -z $option_value ]]; then
                option_value=${option_words[OPTION_WORD_COUNT]-}
                OPTION_WORD_COUNT=$(( OPTION_WORD_COUNT + 1 ))
            fi
            if [[ $final_letters == *"$letter"* ]]; then
                FINAL_OPTION_LETTER=$letter FINAL_OPTION_VALUE=$option_value
                return 0
            fi
            break
        done
    done
    return 0
}

# read_shell_string_command STRING — sets the array SHELL_STRING_WORDS to the
# first words of the command that STRING, the argument of `bash -c`, is for:
# past assignments, `exec` and the commands that only prepare
# (SHELL_SETUP_COMMANDS). It reads plain words, blanks and separators alone, and
# stops at the first character that means anything else to a shell: a quote, a
# `$`, a redirection, a comment, or the end of MAX_SHELL_STRING_CHARS. So it
# never takes a piece of a quoted text for a command. Returns 1 when it stops before it has found the command's name.
read_shell_string_command() {
    local rest=${1:0:MAX_SHELL_STRING_CHARS} word
    # The quote makes a word that is cut short one that is not whole.
    (( ${#1} <= MAX_SHELL_STRING_CHARS )) || rest+='"'
    SHELL_STRING_WORDS=()
    while true; do
        [[ $rest =~ $SHELL_BLANKS_PATTERN ]] && rest=${rest:${#BASH_REMATCH[0]}}
        if [[ $rest =~ $SHELL_SEPARATORS_PATTERN ]]; then
            rest=${rest:${#BASH_REMATCH[0]}}
            (( ${#SHELL_STRING_WORDS[@]} > 0 )) || continue
            [[ $SHELL_SETUP_COMMANDS == *" ${SHELL_STRING_WORDS[0]} "* ]] || break
            SHELL_STRING_WORDS=()
            continue
        fi
        [[ $rest =~ $PLAIN_SHELL_WORD_PATTERN ]] || break
        word=${BASH_REMATCH[0]}
        rest=${rest:${#word}}
        # The word goes on with something that is not plain: it is not whole.
        [[ -z $rest || $rest =~ $SHELL_BLANKS_PATTERN || $rest =~ $SHELL_SEPARATORS_PATTERN ]] || break
        if (( ${#SHELL_STRING_WORDS[@]} == 0 )); then
            [[ $word == exec || $word =~ $SHELL_ASSIGNMENT_PATTERN ]] && continue
        fi
        SHELL_STRING_WORDS+=("$word")
    done
    word=${SHELL_STRING_WORDS[0]-}
    [[ $word =~ $PROGRAM_WORD_PATTERN && $SHELL_SETUP_COMMANDS != *" $word "* &&
       $SHELL_RESERVED_WORDS != *" $word "* ]]
}

# label_script SCRIPT — sets LABEL_SCRIPT_NAME to the basename of SCRIPT, the
# operand of an interpreter, when such a file exists or it is named as a script
# is (SCRIPT_NAME_PATTERN); else leaves it empty.
label_script() {
    local script_name
    path_basename script_name "$1"
    if [[ -f $1 || $script_name =~ $SCRIPT_NAME_PATTERN ]]; then
        LABEL_SCRIPT_NAME=$script_name
    fi
}

# see_through_env WORD... — WORD... are env's own arguments. Sets the array
# WRAPPED_WORDS to the command it runs, past its NAME=value assignments; returns
# 1 when that cannot be told, as after `-S`, whose string env splits itself.
see_through_env() {
    local -a env_words=()
    local word word_index
    for word in "$@"; do
        [[ $word =~ $ENV_SIGNAL_OPTION_PATTERN ]] && word=${word%%=*}
        env_words+=("$word")
    done
    read_options "$ENV_FLAG_LETTERS" "$ENV_VALUE_LETTERS" '' \
        "$ENV_LONG_FLAGS" "$ENV_LONG_VALUES" "${env_words[@]}" || return 1
    word_index=$OPTION_WORD_COUNT
    # A lone `-` is `-i`.
    [[ ${env_words[word_index]-} != - ]] || word_index=$(( word_index + 1 ))
    while [[ ${env_words[word_index]-} == *=* ]]; do
        word_index=$(( word_index + 1 ))
    done
    WRAPPED_WORDS=("${env_words[@]:word_index}")
}

# see_through_timeout WORD... — as see_through_env, for timeout.
see_through_timeout() {
    read_options "$TIMEOUT_FLAG_LETTERS" "$TIMEOUT_VALUE_LETTERS" '' \
        "$TIMEOUT_LONG_FLAGS" "$TIMEOUT_LONG_VALUES" "$@" || return 1
    local -a operands=("${@:OPTION_WORD_COUNT+1}")
    [[ ${operands[0]-} =~ $TIMEOUT_DURATION_PATTERN ]] || return 1
    WRAPPED_WORDS=("${operands[@]:1}")
}

# see_through_systemd_run WORD... — as see_through_env, for systemd-run.
see_through_systemd_run() {
    read_options "$SYSTEMD_RUN_FLAG_LETTERS" "$SYSTEMD_RUN_VALUE_LETTERS" '' \
        "$SYSTEMD_RUN_LONG_FLAGS" "$SYSTEMD_RUN_LONG_VALUES" "$@" || return 1
    WRAPPED_WORDS=("${@:OPTION_WORD_COUNT+1}")
}

# see_through_shell WORD... — as see_through_env, for bash and sh: the
# command of a `-c` string (read_shell_string_command). A script is not seen
# through: it sets LABEL_SCRIPT_NAME (label_script) and returns 1. With `-s` the
# words after the options are arguments, never a script. bash also takes a long
# option with one dash (`-rcfile FILE`), which reads as a row of letters here:
# one ends the search.
see_through_shell() {
    read_options "$SHELL_FLAG_LETTERS" "$SHELL_VALUE_LETTERS" '' \
        "$SHELL_LONG_FLAGS" "$SHELL_LONG_VALUES" "$@" || return 1
    local first_operand=${*:OPTION_WORD_COUNT+1:1} option_word
    for option_word in "${@:1:OPTION_WORD_COUNT}"; do
        [[ $option_word == -* ]] || continue
        [[ "$SHELL_LONG_FLAGS$SHELL_LONG_VALUES" != *" ${option_word#-} "* ]] || return 1
    done
    if [[ $OPTION_LETTERS_SEEN == *c* ]]; then
        read_shell_string_command "$first_operand" || return 1
        WRAPPED_WORDS=("${SHELL_STRING_WORDS[@]}")
        return 0
    fi
    [[ $OPTION_LETTERS_SEEN == *s* ]] || label_script "$first_operand"
    return 1
}

# label_python NAME WORD... — sets LABEL_WORDS, and LABEL_SCRIPT_NAME for a
# script, for the python called NAME with the arguments WORD...: `-m MODULE` is
# labelled as a command called MODULE, and the code of `-c` never shows.
label_python() {
    LABEL_WORDS=("$1")
    shift
    read_options "$PYTHON_FLAG_LETTERS" "$PYTHON_VALUE_LETTERS" "$PYTHON_FINAL_LETTERS" \
        '' "$PYTHON_LONG_VALUES" "$@" || return 0
    case $FINAL_OPTION_LETTER in
        m)
            [[ $FINAL_OPTION_VALUE =~ $PYTHON_MODULE_PATTERN ]] &&
                LABEL_WORDS=("$FINAL_OPTION_VALUE" "${@:OPTION_WORD_COUNT+1}")
            ;;
        '') label_script "${*:OPTION_WORD_COUNT+1:1}" ;;
    esac
    return 0
}

# find_labelled_words ARGV... — sets the array LABEL_WORDS to the words of the
# command that ARGV's label is for, past every wrapper, one inside the other:
# the wrapper's name alone when what it runs cannot be told, as when that seems
# to start with a dash. Sets LABEL_SCRIPT_NAME to the script an interpreter runs, else
# to nothing.
find_labelled_words() {
    local program_name
    local -a WRAPPED_WORDS=("$@")
    LABEL_WORDS=() LABEL_SCRIPT_NAME=''
    while (( ${#WRAPPED_WORDS[@]} > 0 )); do
        LABEL_WORDS=("${WRAPPED_WORDS[@]}")
        path_basename program_name "${LABEL_WORDS[0]}"
        WRAPPED_WORDS=()
        case $program_name in
            env) see_through_env "${LABEL_WORDS[@]:1}" ;;
            timeout) see_through_timeout "${LABEL_WORDS[@]:1}" ;;
            systemd-run) see_through_systemd_run "${LABEL_WORDS[@]:1}" ;;
            bash|sh) see_through_shell "${LABEL_WORDS[@]:1}" ;;
            *)
                [[ $program_name =~ $PYTHON_NAME_PATTERN ]] &&
                    label_python "$program_name" "${LABEL_WORDS[@]:1}"
                return 0
                ;;
        esac
        LABEL_WORDS=("$program_name")
        [[ ${WRAPPED_WORDS[0]-} != -* ]] || WRAPPED_WORDS=()
    done
}

# command_label ARGV... — prints the label of the command ARGV, past the
# wrappers that only start it (find_labelled_words): the basename of its first
# word, plus the script an interpreter runs, or its second word when that is a
# subcommand (SUBCOMMAND_PATTERN), or the basename of the second word when it
# names an existing file. A first word that is neither a file nor made as a
# program's name or path is (PROGRAM_WORD_PATTERN) is an assignment, a URL or a whole
# command line, and is not shown. A caller with --label text passes that through unchanged instead. Returns 0.
command_label() {
    # So that a-z in a pattern is those 26 letters, in every locale.
    local LC_ALL=C
    local program_word label_text second_word second_word_name
    local -a LABEL_WORDS
    local LABEL_SCRIPT_NAME
    find_labelled_words "$@"
    program_word=${LABEL_WORDS[0]-}
    if [[ ! -f $program_word && ! $program_word =~ $PROGRAM_WORD_PATTERN ]]; then
        printf '%s\n' "$UNNAMED_COMMAND_LABEL"
        return 0
    fi
    path_basename label_text "$program_word"
    second_word=${LABEL_WORDS[1]-}
    if [[ -n $LABEL_SCRIPT_NAME ]]; then
        label_text+=" $LABEL_SCRIPT_NAME"
    elif [[ $second_word =~ $SUBCOMMAND_PATTERN ]]; then
        [[ $TEXT_PROGRAMS == *" $label_text "* ]] || label_text+=" $second_word"
    elif [[ -n $second_word && -e $second_word ]]; then
        path_basename second_word_name "$second_word"
        label_text+=" $second_word_name"
    fi
    printf '%s\n' "$label_text"
}

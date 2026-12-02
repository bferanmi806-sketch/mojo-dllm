#!/usr/bin/env bash
# session.sh: one MFA prompt, then a credential session of several hours that launch.sh, results.sh and kill.sh
# pick up on their own. A run takes hours, and kill.sh must still work at the end.
#
#   ! bash scripts/ec2/session.sh [--hours N] [--role-profile NAME]
#   bash session.sh --revoke
#
# --hours N        length of the session: user session 1-36 (default 6); role session 1-12 (default 4)
# --role-profile   assume the role of that aws profile (directly from the key profile with MFA, so the role's own
#                  maximum session length applies; if AWS refuses the length it retries with one hour and says so)
# Touches: state/session.env (mode 600) holds the temporary credentials. Nothing in AWS changes.
# Revert: `session.sh --revoke` deletes the file. The credentials themselves expire on their own and AWS cannot
# revoke them early, so treat the file like a password until then.
# Exit: 0 session stored, 1 failed, 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
# shellcheck source=common.sh
. "$HERE/common.sh"

HOURS=""
ROLE_PROFILE=""
REVOKE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --hours) HOURS="${2:-}"; shift ;;
        --role-profile) ROLE_PROFILE="${2:-}"; shift ;;
        --revoke) REVOKE=1 ;;
        -h | --help) sed -n '2,16p' "$0"; exit 0 ;;
        *) echo "session.sh: unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done
FILE="$EC2_STATE_DIR/session.env"
if [ "$REVOKE" = 1 ]; then
    rm -f "$FILE" && say "removed $FILE"
    exit 0
fi
if [ -n "$ROLE_PROFILE" ]; then
    MAXH=12
    : "${HOURS:=4}"
else
    MAXH=36
    : "${HOURS:=6}"
fi
[[ $HOURS =~ ^[0-9]+$ ]] && [ "$HOURS" -ge 1 ] && [ "$HOURS" -le "$MAXH" ] || { echo "session.sh: --hours must be 1 to $MAXH" >&2; exit 2; }
[ -z "$ROLE_PROFILE" ] || [[ $ROLE_PROFILE =~ ^[A-Za-z0-9._@-]+$ ]] || { echo "session.sh: odd profile name" >&2; exit 2; }

echo "== MFA =="
echo "Opening a ${HOURS}-hour AWS session$([ -n "$ROLE_PROFILE" ] && echo " as the role of profile $ROLE_PROFILE"). Have the authenticator app ready."
unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
find_base_profile || { say "!! no base profile" >&2; exit 1; }
say "base profile: $BASE"
mfa_serial_for "$BASE" || { say "!! no MFA serial" >&2; exit 1; }
say "MFA device: $SERIAL"
read -r -p "MFA code (6 digits): " CODE
[[ $CODE =~ ^[0-9]{6}$ ]] || { echo "!! the MFA code must be 6 digits; nothing was called" >&2; exit 2; }

SECS=$((HOURS * 3600))
if [ -n "$ROLE_PROFILE" ]; then
    ROLE="$(aws configure get role_arn --profile "$ROLE_PROFILE" 2>/dev/null)" || ROLE=""
    [ -n "$ROLE" ] || { say "!! profile $ROLE_PROFILE has no role_arn" >&2; exit 1; }
    EXT="$(aws configure get external_id --profile "$ROLE_PROFILE" 2>/dev/null)" || EXT=""
    assume() { # $1 = seconds
        local a=(--profile "$BASE" --role-arn "$ROLE" --role-session-name dgrun --serial-number "$SERIAL" --token-code "$CODE" --duration-seconds "$1" --output json)
        [ -n "$EXT" ] && a+=(--external-id "$EXT")
        aws sts assume-role "${a[@]}" 2>&1
    }
    JSON="$(assume "$SECS")" || {
        if [[ $JSON == *DurationSeconds* || $JSON == *MaxSessionDuration* ]]; then
            say "the role does not allow ${HOURS} h; retrying with 1 h (the session will end before a long run does)"
            SECS=3600
            JSON="$(assume 3600)" || { say "!! assume-role failed: ${JSON:0:300}" >&2; exit 1; }
        else
            say "!! assume-role failed: ${JSON:0:300}" >&2
            exit 1
        fi
    }
else
    JSON="$(aws sts get-session-token --profile "$BASE" --serial-number "$SERIAL" --token-code "$CODE" \
        --duration-seconds "$SECS" --output json 2>&1)" || { say "!! get-session-token failed: ${JSON:0:300}" >&2; exit 1; }
fi
unset CODE
use_creds "$JSON" || { say "!! could not read the session credentials" >&2; exit 1; }
unset JSON
ARN="$(aws sts get-caller-identity --query Arn --output text 2>&1)" || { say "!! the new credentials do not work: ${ARN:0:200}" >&2; exit 1; }

EXP=$(($(date +%s) + SECS - 120))
umask 077
TMP="$(mktemp "$EC2_STATE_DIR/.session.XXXXXX")" || exit 1
{
    echo "# expires_epoch=$EXP"
    printf 'export AWS_ACCESS_KEY_ID=%q\n' "$AWS_ACCESS_KEY_ID"
    printf 'export AWS_SECRET_ACCESS_KEY=%q\n' "$AWS_SECRET_ACCESS_KEY"
    printf 'export AWS_SESSION_TOKEN=%q\n' "$AWS_SESSION_TOKEN"
} >"$TMP"
chmod 600 "$TMP" && mv "$TMP" "$FILE" || { rm -f "$TMP"; say "!! could not store the session" >&2; exit 1; }
say "session stored for $ARN"
say "expires $(date -d "@$EXP" '+%F %T') ($((SECS / 3600)) h). launch.sh, results.sh and kill.sh use it automatically."
say "when the run is over: bash $HERE/session.sh --revoke"

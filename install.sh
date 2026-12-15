#!/usr/bin/env bash
#
# Installs Hotsock in your AWS account.
#
# Get your own command, with your Hotsock account's external ID and an
# install token, at https://licensing.hotsock.io/install. It looks like:
#
#   curl -fsSL https://raw.githubusercontent.com/hotsock/installer-permissions/main/install.sh | bash -s -- \
#     --region us-east-1 --external-id hsx_... --token hst_...
#
# Run it in AWS CloudShell, or anywhere with AWS CLI v2 and administrator
# credentials for the account. Everything happens in your account, with your
# credentials, through CloudFormation:
#
#   1. The installer permissions stack, once per AWS account: the role
#      CloudFormation uses to manage Hotsock, the permissions boundary every
#      Hotsock role is held to, and the roles Hotsock's licensing and support
#      can assume, which require your external ID.
#      https://github.com/hotsock/installer-permissions
#   2. Connects this AWS account to your Hotsock account by having the
#      licensing service verify HotsockLicensingRole with your external ID.
#   3. The Hotsock stack, created by CloudFormation as HotsockInstallerRole.
#
# Hotsock gets no access to install or change anything in your account.

set -euo pipefail

main() {
  REGION=""
  EXTERNAL_ID=""
  TOKEN=""
  STACK_NAME="Hotsock"
  PERMISSIONS_STACK_NAME="HotsockInstallerPermissions"
  TEMPLATE_URL=""
  PERMISSIONS_TEMPLATE_URL=""
  REPLACE_EXTERNAL_ID=0
  DRY_RUN=0
  SITE_URL="${HOTSOCK_LICENSING_URL:-https://licensing.hotsock.io}"
  POLL_SECONDS="${HOTSOCK_INSTALL_POLL_SECONDS:-10}"

  while [ $# -gt 0 ]; do
    case "$1" in
      --region) REGION="$(option_value "$@")"; shift 2 ;;
      --external-id) EXTERNAL_ID="$(option_value "$@")"; shift 2 ;;
      --token) TOKEN="$(option_value "$@")"; shift 2 ;;
      --stack-name) STACK_NAME="$(option_value "$@")"; shift 2 ;;
      --permissions-stack-name) PERMISSIONS_STACK_NAME="$(option_value "$@")"; shift 2 ;;
      --template-url) TEMPLATE_URL="$(option_value "$@")"; shift 2 ;;
      --permissions-template-url) PERMISSIONS_TEMPLATE_URL="$(option_value "$@")"; shift 2 ;;
      --replace-external-id) REPLACE_EXTERNAL_ID=1; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      -h | --help) usage; exit 0 ;;
      *) usage >&2; fail "Unknown option: $1" ;;
    esac
  done

  [ -n "$REGION" ] || REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
  [ -n "$REGION" ] || fail "Pass --region, the AWS region to install Hotsock in."
  matches "$REGION" '^[a-z]{2,4}(-[a-z]+)+-[0-9]+$' || fail "--region \"$REGION\" isn't an AWS region."
  [ -n "$EXTERNAL_ID" ] || fail "Pass --external-id. Your install command at $SITE_URL/install has it."
  matches "$EXTERNAL_ID" '^[A-Za-z0-9_+=,.@:/-]{2,128}$' || fail "--external-id isn't valid. Copy the command again from $SITE_URL/install"
  [ -n "$TOKEN" ] || fail "Pass --token. Your install command at $SITE_URL/install has it."
  { matches "$TOKEN" '^[A-Za-z0-9_.:/=+@-]+$' && [ "${#TOKEN}" -le 256 ]; } || fail "--token isn't valid. Copy the command again from $SITE_URL/install"
  matches "$STACK_NAME" '^[A-Za-z][A-Za-z0-9-]{0,127}$' || fail "--stack-name must start with a letter and contain only letters, numbers and hyphens."
  matches "$PERMISSIONS_STACK_NAME" '^[A-Za-z][A-Za-z0-9-]{0,127}$' || fail "--permissions-stack-name must start with a letter and contain only letters, numbers and hyphens."

  command -v aws >/dev/null 2>&1 || fail "The AWS CLI isn't installed. Run this in AWS CloudShell: https://console.aws.amazon.com/cloudshell/home"
  case "$(aws --version 2>&1)" in
    aws-cli/1.*) fail "AWS CLI v2 is required. Run this in AWS CloudShell: https://console.aws.amazon.com/cloudshell/home" ;;
  esac

  case "$REGION" in
    us-gov-*) TEMPLATES_REGION="us-gov-west-1" ;;
    *) TEMPLATES_REGION="us-west-2" ;;
  esac
  [ -n "$PERMISSIONS_TEMPLATE_URL" ] ||
    PERMISSIONS_TEMPLATE_URL="https://hotsock-stack-templates-$TEMPLATES_REGION.s3.$TEMPLATES_REGION.amazonaws.com/installer-permissions.yml"
  [ -n "$TEMPLATE_URL" ] ||
    TEMPLATE_URL="https://hotsock-stack-templates-$REGION.s3.$REGION.amazonaws.com/hotsock-v1.x.yml"

  local identity
  identity="$(aws sts get-caller-identity --region "$REGION" --query '[Account,Arn]' --output text 2>&1)" ||
    fail "Couldn't use your AWS credentials in $REGION:
$identity"
  ACCOUNT="$(printf '%s' "$identity" | cut -f1)"
  CALLER_ARN="$(printf '%s' "$identity" | cut -f2)"
  PARTITION="$(printf '%s' "$CALLER_ARN" | cut -d: -f2)"
  INSTALLER_ROLE_ARN="arn:$PARTITION:iam::$ACCOUNT:role/hotsock/HotsockInstallerRole"

  say "Installing Hotsock"
  say "  AWS account  $ACCOUNT"
  say "  Region       $REGION"
  say "  Stack        $STACK_NAME"
  say "  Running as   $CALLER_ARN"
  [ "$DRY_RUN" -eq 0 ] || say "  Dry run: nothing will be created or changed."

  set_up_permissions
  connect_aws_account
  install_hotsock
}

usage() {
  cat <<'EOF'
Installs Hotsock in your AWS account.

Usage: install.sh --region REGION --external-id ID --token TOKEN [options]

Get the command for your Hotsock account at https://licensing.hotsock.io/install

  --region REGION          AWS region to install Hotsock in.
  --external-id ID         Your Hotsock account's external ID.
  --token TOKEN            Your install token. It expires after 24 hours.

Options:
  --stack-name NAME        Name of the Hotsock stack. Default: Hotsock
  --permissions-stack-name NAME
                           Name for the installer permissions stack, if this
                           AWS account doesn't have one yet.
                           Default: HotsockInstallerPermissions
  --template-url URL       Hotsock template to install.
  --permissions-template-url URL
                           Installer permissions template to install.
  --replace-external-id    Move an AWS account that's set up for a different
                           Hotsock account to this one.
  --dry-run                Show what would be done without changing anything.
  -h, --help               Show this help.
EOF
}

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
fail() {
  printf '\nError: %s\n' "$*" >&2
  exit 1
}

matches() { printf '%s' "$1" | grep -Eq -- "$2"; }

option_value() {
  [ $# -ge 2 ] || fail "$1 needs a value."
  printf '%s' "$2"
}

cfn() { aws cloudformation --region "$CFN_REGION" --output text "$@"; }

# stack_status prints the stack's status, or nothing if it doesn't exist.
stack_status() {
  local out
  if out="$(cfn describe-stacks --stack-name "$1" --query 'Stacks[0].StackStatus' 2>&1)"; then
    printf '%s' "$out"
  elif printf '%s' "$out" | grep -q 'does not exist'; then
    return 0
  else
    fail "Couldn't look up the stack $1 in $CFN_REGION:
$out"
  fi
}

# newest_event prints the ID of the stack's most recent event.
newest_event() {
  local id
  id="$(cfn describe-stack-events --no-paginate --stack-name "$1" --query 'StackEvents[0].EventId' 2>/dev/null)" || id=""
  [ "$id" != "None" ] || id=""
  printf '%s' "$id"
}

# print_progress prints the resources that finished since the last call.
# LAST_EVENT is the newest event already shown.
print_progress() {
  local rows id status logical fresh="" newest=""
  rows="$(cfn describe-stack-events --no-paginate --stack-name "$1" \
    --query 'StackEvents[].[EventId,ResourceStatus,LogicalResourceId]' 2>/dev/null)" || return 0
  while IFS="$(printf '\t')" read -r id status logical; do
    [ -n "$id" ] || continue
    [ "$id" != "$LAST_EVENT" ] || break
    [ -n "$newest" ] || newest="$id"
    case "$status" in
      *_IN_PROGRESS) ;;
      *)
        # Events come newest first.
        fresh="$(printf '    %-22s %s' "$status" "$logical")
$fresh"
        ;;
    esac
  done <<EOF
$rows
EOF
  [ -z "$newest" ] || LAST_EVENT="$newest"
  [ -z "$fresh" ] || printf '%s' "$fresh"
}

# report_failures prints why a stack failed, following failed nested stacks
# to the resource that caused it.
report_failures() {
  local stack_id="$1" indent="$2" depth="$3" rows logical type physical reason
  rows="$(cfn describe-stack-events --stack-name "$stack_id" \
    --query 'reverse(StackEvents)[?ends_with(ResourceStatus, `FAILED`)].[LogicalResourceId,ResourceType,PhysicalResourceId,ResourceStatusReason]' 2>/dev/null)" || return 0
  [ -n "$rows" ] || return 0
  while IFS="$(printf '\t')" read -r logical type physical reason; do
    [ -n "$logical" ] || continue
    case "$reason" in
      "Resource creation cancelled" | "Resource update cancelled" | None) continue ;;
      "The following resource(s) failed to"*) continue ;;
    esac
    printf '%s%s: %s\n' "$indent" "$logical" "$reason" >&2
    if [ "$type" = "AWS::CloudFormation::Stack" ] && [ "$physical" != "$stack_id" ] && [ "$depth" -lt 3 ]; then
      case "$physical" in
        arn:*) report_failures "$physical" "$indent  " $((depth + 1)) ;;
      esac
    fi
  done <<EOF
$rows
EOF
}

# wait_for_stack follows a stack until it's done, and exits if it fails.
wait_for_stack() {
  local stack_id="$1" what="$2" status started_at="$LAST_EVENT" quiet=0
  while :; do
    status="$(stack_status "$stack_id")"
    print_progress "$stack_id"
    case "$status" in
      CREATE_COMPLETE | UPDATE_COMPLETE)
        # A stack that was complete before an update stays that way for a
        # moment, so wait for the update to show up.
        if [ "$LAST_EVENT" != "$started_at" ] || [ "$quiet" -ge 3 ]; then
          return 0
        fi
        quiet=$((quiet + 1))
        ;;
      *ROLLBACK* | *FAILED | DELETE_* | "")
        printf '\nError: %s failed (%s):\n\n' "$what" "${status:-stack is gone}" >&2
        report_failures "$stack_id" "  " 0
        return 1
        ;;
    esac
    sleep "$POLL_SECONDS"
  done
}

# run_or_print runs a command that changes something, or prints it on a dry
# run.
run_or_print() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '    Would run:' >&2
    local arg
    for arg in "$@"; do
      case "$arg" in
        cfn) arg="aws cloudformation --region $CFN_REGION" ;;
      esac
      printf ' %s' "$arg" >&2
    done
    printf '\n' >&2
    return 0
  fi
  "$@"
}

# find_permissions_stack sets PERMISSIONS_STACK_ID to the stack that manages
# this account's HotsockInstallerRole. The roles are account-wide, so the
# stack may be in any region. Returns 1 if the account has no such role.
find_permissions_stack() {
  local out regions region tmp
  PERMISSIONS_STACK_ID=""
  if ! out="$(aws iam get-role --role-name HotsockInstallerRole --output text \
    --query 'Role.Tags[?Key==`hotsock:installer-permissions-stack`].Value | [0]' 2>&1)"; then
    printf '%s' "$out" | grep -q 'NoSuchEntity' && return 1
    fail "Couldn't check for the HotsockInstallerRole IAM role:
$out"
  fi
  case "$out" in
    arn:*)
      PERMISSIONS_STACK_ID="$out"
      return 0
      ;;
  esac

  # Stacks created before the role was tagged: look for it in each region.
  regions="$(aws ec2 describe-regions --region "$REGION" --query 'Regions[].RegionName' --output text 2>/dev/null)" || regions="$REGION"
  tmp="$(mktemp -d)"
  for region in $regions; do
    (AWS_MAX_ATTEMPTS=1 aws cloudformation describe-stack-resources --region "$region" --output text \
      --cli-connect-timeout 5 --cli-read-timeout 15 --physical-resource-id HotsockInstallerRole \
      --query 'StackResources[?ResourceType==`AWS::IAM::Role`] | [0].StackId' >"$tmp/$region" 2>/dev/null || true) &
  done
  wait
  PERMISSIONS_STACK_ID="$(cat "$tmp"/* 2>/dev/null | grep '^arn:' | head -n 1 || true)"
  rm -r "$tmp"
  [ -n "$PERMISSIONS_STACK_ID" ] || fail "This AWS account has a HotsockInstallerRole IAM role, but no CloudFormation stack that manages it could be found.
If you created the installer permissions stack in a region that's disabled for you, or without CloudFormation, set the external ID
$EXTERNAL_ID on the trust policies of HotsockLicensingRole and HotsockSupportRole yourself, or contact support@hotsock.io."
}

set_up_permissions() {
  step "Installer permissions"
  local parameters="ParameterKey=ExternalIdParameter,ParameterValue=$EXTERNAL_ID"

  if ! find_permissions_stack; then
    CFN_REGION="$REGION"
    say "    Creating the $PERMISSIONS_STACK_NAME stack in $REGION."
    local stack_id
    stack_id="$(run_or_print cfn create-stack --stack-name "$PERMISSIONS_STACK_NAME" \
      --template-url "$PERMISSIONS_TEMPLATE_URL" --parameters "$parameters" \
      --capabilities CAPABILITY_NAMED_IAM --tags Key=hotsock:service,Value=Hotsock \
      --query StackId)" || exit 1
    [ "$DRY_RUN" -eq 0 ] || return 0
    LAST_EVENT=""
    wait_for_stack "$stack_id" "Creating the installer permissions stack" || exit 1
    return 0
  fi

  CFN_REGION="$(printf '%s' "$PERMISSIONS_STACK_ID" | cut -d: -f4)"
  local name details status current
  name="$(printf '%s' "$PERMISSIONS_STACK_ID" | cut -d/ -f2)"
  details="$(cfn describe-stacks --stack-name "$PERMISSIONS_STACK_ID" \
    --query 'Stacks[0].[StackStatus, Parameters[?ParameterKey==`ExternalIdParameter`].ParameterValue | [0]]' 2>&1)" ||
    fail "Couldn't read the $name stack in $CFN_REGION:
$details"
  status="$(printf '%s' "$details" | cut -f1)"
  current="$(printf '%s' "$details" | cut -f2)"
  [ "$current" != "None" ] || current=""

  if [ "$current" = "$EXTERNAL_ID" ]; then
    say "    Already set up for your Hotsock account ($name in $CFN_REGION)."
    return 0
  fi
  if [ -n "$current" ] && [ "$REPLACE_EXTERNAL_ID" -eq 0 ]; then
    fail "This AWS account is set up for a different Hotsock account (external ID $current, in the $name stack in $CFN_REGION).
Sign in to that Hotsock account for its install command. To move this AWS account to your Hotsock account instead,
add --replace-external-id to the command. Installations licensed to the other Hotsock account will stop reporting to it."
  fi
  case "$status" in
    CREATE_COMPLETE | UPDATE_COMPLETE | UPDATE_ROLLBACK_COMPLETE) ;;
    *) fail "The $name stack in $CFN_REGION is $status. Fix or finish that in CloudFormation, then run this again." ;;
  esac

  say "    Updating the $name stack in $CFN_REGION with your Hotsock account's external ID."
  LAST_EVENT="$(newest_event "$PERMISSIONS_STACK_ID")"
  run_or_print cfn update-stack --stack-name "$PERMISSIONS_STACK_ID" \
    --template-url "$PERMISSIONS_TEMPLATE_URL" --parameters "$parameters" \
    --capabilities CAPABILITY_NAMED_IAM --query StackId >/dev/null || exit 1
  [ "$DRY_RUN" -eq 0 ] || return 0
  wait_for_stack "$PERMISSIONS_STACK_ID" "Updating the installer permissions stack" || exit 1
}

# connect_aws_account links this AWS account to the Hotsock account before
# creating the Hotsock stack. The licensing service verifies ownership by
# assuming HotsockLicensingRole with the customer's external ID, which can
# take a few seconds to propagate when the role was just created.
connect_aws_account() {
  step "Connect AWS account"
  if [ "$DRY_RUN" -eq 1 ]; then
    say "    Would connect AWS account $ACCOUNT in $REGION at $SITE_URL/api/aws_accounts/connect."
    return 0
  fi

  command -v curl >/dev/null 2>&1 || fail "curl is required to connect your AWS account."

  local attempt=0 payload resp code body msg
  payload="$(printf '{"account_id":"%s","token":"%s","region":"%s"}' "$ACCOUNT" "$TOKEN" "$REGION")"
  while :; do
    if ! resp="$(curl -sS -w '\n%{http_code}' -X POST \
      -H 'Content-Type: application/json' \
      -d "$payload" \
      "$SITE_URL/api/aws_accounts/connect" 2>&1)"; then
      fail "Couldn't reach $SITE_URL to connect your AWS account:
$resp"
    fi
    code="$(printf '%s' "$resp" | tail -n 1)"
    body="$(printf '%s' "$resp" | sed '$d')"
    if [ "$code" = "200" ]; then
      say "    Connected AWS account $ACCOUNT to your Hotsock account."
      return 0
    fi
    attempt=$((attempt + 1))
    if [ "$code" = "503" ] && [ "$attempt" -lt 12 ]; then
      sleep 5
      continue
    fi
    msg="$(printf '%s' "$body" | sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
    [ -n "$msg" ] || msg="HTTP $code: $body"
    fail "Couldn't connect AWS account $ACCOUNT: $msg"
  done
}

# create_hotsock_stack prints the new stack's ID. A role that was just
# created can take a few seconds before CloudFormation can assume it.
create_hotsock_stack() {
  local attempt=0 out
  while :; do
    if out="$(cfn create-stack --stack-name "$STACK_NAME" --template-url "$TEMPLATE_URL" \
      --role-arn "$INSTALLER_ROLE_ARN" \
      --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
      --tags Key=hotsock:service,Value=Hotsock --query StackId 2>&1)"; then
      printf '%s' "$out"
      return 0
    fi
    attempt=$((attempt + 1))
    if printf '%s' "$out" | grep -q 'is invalid or cannot be assumed' && [ "$attempt" -lt 12 ]; then
      sleep 5
      continue
    fi
    fail "Couldn't create the $STACK_NAME stack:
$out"
  done
}

install_hotsock() {
  step "Hotsock"
  CFN_REGION="$REGION"
  local status stack_id=""
  status="$(stack_status "$STACK_NAME")"

  # A stack left by an install that failed holds nothing and can only be
  # deleted, so it's replaced.
  case "$status" in
    ROLLBACK_IN_PROGRESS | ROLLBACK_COMPLETE | DELETE_IN_PROGRESS)
      say "    Removing the $STACK_NAME stack left by an earlier install that failed."
      if [ "$DRY_RUN" -eq 0 ]; then
        while [ "$status" = "ROLLBACK_IN_PROGRESS" ]; do
          sleep "$POLL_SECONDS"
          status="$(stack_status "$STACK_NAME")"
        done
        [ "$status" != "ROLLBACK_COMPLETE" ] || cfn delete-stack --stack-name "$STACK_NAME"
        while [ "$status" = "ROLLBACK_COMPLETE" ] || [ "$status" = "DELETE_IN_PROGRESS" ]; do
          sleep "$POLL_SECONDS"
          status="$(stack_status "$STACK_NAME")"
        done
      else
        status=""
      fi
      ;;
  esac

  case "$status" in
    "")
      say "    Creating the $STACK_NAME stack in $REGION. This takes about 6 minutes."
      if [ "$DRY_RUN" -eq 1 ]; then
        run_or_print cfn create-stack --stack-name "$STACK_NAME" \
          --template-url "$TEMPLATE_URL" --role-arn "$INSTALLER_ROLE_ARN" \
          --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND --tags Key=hotsock:service,Value=Hotsock
        say ""
        say "Dry run complete. Nothing was created or changed."
        return 0
      fi
      stack_id="$(create_hotsock_stack)" || exit 1
      ;;
    CREATE_IN_PROGRESS)
      say "    The $STACK_NAME stack is already being created. Following it."
      ;;
    CREATE_COMPLETE | UPDATE_COMPLETE | UPDATE_IN_PROGRESS | UPDATE_COMPLETE_CLEANUP_IN_PROGRESS | UPDATE_ROLLBACK_COMPLETE)
      say "    Hotsock is already installed in the $STACK_NAME stack in $REGION, so there's nothing to do."
      say "    To install another in this region, add --stack-name with a different name."
      return 0
      ;;
    *)
      fail "The $STACK_NAME stack in $REGION is $status. Fix or delete it in CloudFormation, then run this again."
      ;;
  esac

  [ -n "$stack_id" ] || stack_id="$(cfn describe-stacks --stack-name "$STACK_NAME" --query 'Stacks[0].StackId')"
  LAST_EVENT=""
  if ! wait_for_stack "$stack_id" "Installing Hotsock"; then
    cat >&2 <<EOF

CloudFormation is rolling the stack back, so nothing is left running.
Once you've fixed the cause, run the command again. If the install token
expired, get a new command at $SITE_URL/install
EOF
    exit 1
  fi

  say ""
  say "Hotsock is installed."
  say ""
  cfn describe-stacks --stack-name "$stack_id" \
    --query 'Stacks[0].Outputs[?OutputKey==`WebSocketsAwsWssUrl` || OutputKey==`HttpApiUrl` || OutputKey==`WebConsoleHttpUrl` || OutputKey==`InstallationVersion`].[OutputKey,OutputValue]' |
    while IFS="$(printf '\t')" read -r key value; do
      printf '  %-20s %s\n' "$key" "$value"
    done
  say ""
  say "Your installation:  $SITE_URL"
  say "Next, set up authentication:  https://www.hotsock.io/docs/connections/authentication/"
}

main "$@"

#!/usr/bin/env bash
# Tests install.sh against a stand-in AWS CLI (test/bin/aws).
#
#   test/install-test.sh
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../install.sh"
failures=0
tab="$(printf '\t')"

EXTERNAL_ID="hsx_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TOKEN="hst_c2VjcmV0LXRva2VuLXZhbHVl"
PERMISSIONS_ID="arn:aws:cloudformation:us-west-2:111111111111:stack/HotsockInstallerPermissions/11111111-2222-3333-4444-555555555555"

# start NAME begins a test with empty AWS state.
start() {
  test_name="$1"
  FAKE_AWS_STATE="$(mktemp -d)"
  export FAKE_AWS_STATE
  : >"$FAKE_AWS_STATE/calls"
  printf 'CREATE_IN_PROGRESS\nCREATE_COMPLETE\n' >"$FAKE_AWS_STATE/plan.create.HotsockInstallerPermissions"
  printf 'UPDATE_IN_PROGRESS\nUPDATE_COMPLETE\n' >"$FAKE_AWS_STATE/plan.update.HotsockInstallerPermissions"
  printf 'CREATE_IN_PROGRESS\nCREATE_IN_PROGRESS\nCREATE_COMPLETE\n' >"$FAKE_AWS_STATE/plan.create.Hotsock"
  printf 'e3\tCREATE_COMPLETE\tHotsock\ne2\tCREATE_COMPLETE\tLicenser\ne1\tCREATE_IN_PROGRESS\tLicenser\n' >"$FAKE_AWS_STATE/events.Hotsock"
}

# An AWS account that already has the installer permissions stack.
with_permissions_stack() { # external ID, or "" for a stack from before external IDs
  echo "CREATE_COMPLETE" >"$FAKE_AWS_STATE/status.HotsockInstallerPermissions"
  [ -z "$1" ] || printf '%s' "$1" >"$FAKE_AWS_STATE/external-id.HotsockInstallerPermissions"
  printf 'old-event\tCREATE_COMPLETE\tHotsockInstallerPermissions\n' >"$FAKE_AWS_STATE/events.HotsockInstallerPermissions"
}

run() {
  output="$(PATH="$here/bin:$PATH" HOTSOCK_INSTALL_POLL_SECONDS=0 bash "$script" "$@" 2>&1)"
  status=$?
  calls="$(cat "$FAKE_AWS_STATE/calls")"
}

install() { run --region us-east-1 --external-id "$EXTERNAL_ID" --token "$TOKEN" "$@"; }

not_ok() {
  failures=$((failures + 1))
  printf 'FAIL %s: %s\n--- output\n%s\n--- calls\n%s\n---\n' "$test_name" "$1" "$output" "$calls"
}
exits() { [ "$status" -eq "$1" ] || not_ok "exit status $status, want $1"; }
prints() { printf '%s' "$output" | grep -qF -- "$1" || not_ok "output doesn't have: $1"; }
never_prints() { ! printf '%s' "$output" | grep -qF -- "$1" || not_ok "output has: $1"; }
calls_aws() { printf '%s' "$calls" | grep -qE -- "$1" || not_ok "no AWS call matching: $1"; }
never_calls_aws() { ! printf '%s' "$calls" | grep -qE -- "$1" || not_ok "unexpected AWS call matching: $1"; }
changes_nothing() { never_calls_aws '(create|update|delete)-stack'; }

start "a new AWS account gets the permissions stack, connects, then gets Hotsock"
echo 2 >"$FAKE_AWS_STATE/connect-503s"
echo 2 >"$FAKE_AWS_STATE/assume-failures"
install
exits 0
prints "AWS account  111111111111"
prints "Creating the HotsockInstallerPermissions stack in us-east-1."
prints "Connected AWS account 111111111111 to your Hotsock account."
prints "CREATE_COMPLETE        Licenser"
prints "Hotsock is installed."
prints "wss://abc123.execute-api.us-east-1.amazonaws.com/v1"
never_prints "$TOKEN"
calls_aws "^cloudformation --region us-east-1 --output text create-stack --stack-name HotsockInstallerPermissions --template-url https://hotsock-stack-templates-us-west-2.s3.us-west-2.amazonaws.com/installer-permissions.yml --parameters ParameterKey=ExternalIdParameter,ParameterValue=$EXTERNAL_ID --capabilities CAPABILITY_NAMED_IAM "
calls_aws "create-stack --stack-name Hotsock --template-url https://hotsock-stack-templates-us-east-1.s3.us-east-1.amazonaws.com/hotsock-v1.x.yml --role-arn arn:aws:iam::111111111111:role/hotsock/HotsockInstallerRole --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND "
never_calls_aws "InstallTokenParameter"
# Both connecting the account and creating the stack retried while IAM propagated.
[ "$(grep -c '/api/aws_accounts/connect ' "$FAKE_AWS_STATE/connect-calls")" -eq 3 ] || not_ok "expected 3 attempts to connect the AWS account"
[ "$(printf '%s\n' "$calls" | grep -c 'create-stack --stack-name Hotsock ')" -eq 3 ] || not_ok "expected 3 attempts to create the Hotsock stack"

start "a rejected account connection fails fast before creating the Hotsock stack"
echo "$PERMISSIONS_ID" >"$FAKE_AWS_STATE/role-tag"
with_permissions_stack "$EXTERNAL_ID"
printf '{"message":"The install token has expired."}\n400' >"$FAKE_AWS_STATE/connect-error"
install
exits 1
prints "Couldn't connect AWS account 111111111111: The install token has expired."
never_calls_aws "create-stack --stack-name Hotsock"

start "a permissions stack from before external IDs is updated where it lives"
echo "None" >"$FAKE_AWS_STATE/role-tag"
echo "$PERMISSIONS_ID" >"$FAKE_AWS_STATE/role-stack.us-west-2"
with_permissions_stack ""
install
exits 0
prints "Updating the HotsockInstallerPermissions stack in us-west-2 with your Hotsock account's external ID."
prints "UPDATE_COMPLETE        LicensingRole"
never_prints "CREATE_COMPLETE        HotsockInstallerPermissions"
calls_aws "^cloudformation --region us-west-2 --output text update-stack --stack-name $PERMISSIONS_ID --template-url .*installer-permissions.yml --parameters ParameterKey=ExternalIdParameter,ParameterValue=$EXTERNAL_ID --capabilities CAPABILITY_NAMED_IAM"
never_calls_aws "create-stack --stack-name HotsockInstallerPermissions"
calls_aws "^cloudformation --region us-east-1 --output text create-stack --stack-name Hotsock "

start "a permissions stack with this external ID is left alone"
echo "$PERMISSIONS_ID" >"$FAKE_AWS_STATE/role-tag"
with_permissions_stack "$EXTERNAL_ID"
install --stack-name Staging --template-url https://example.com/hotsock.yml
exits 1 # there's no plan for a stack called Staging in the stand-in
never_calls_aws "update-stack"
never_calls_aws "describe-regions"
prints "Already set up for your Hotsock account (HotsockInstallerPermissions in us-west-2)."
calls_aws "create-stack --stack-name Staging --template-url https://example.com/hotsock.yml "

start "an AWS account set up for another Hotsock account is refused"
echo "$PERMISSIONS_ID" >"$FAKE_AWS_STATE/role-tag"
with_permissions_stack "hsx_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
install
exits 1
prints "set up for a different Hotsock account (external ID hsx_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
prints "--replace-external-id"
changes_nothing

start "--replace-external-id moves the AWS account"
echo "$PERMISSIONS_ID" >"$FAKE_AWS_STATE/role-tag"
with_permissions_stack "hsx_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
install --replace-external-id
exits 0
calls_aws "update-stack --stack-name $PERMISSIONS_ID .*ParameterValue=$EXTERNAL_ID"

start "a permissions stack that's mid-update is not touched"
echo "$PERMISSIONS_ID" >"$FAKE_AWS_STATE/role-tag"
with_permissions_stack ""
echo "UPDATE_IN_PROGRESS" >"$FAKE_AWS_STATE/status.HotsockInstallerPermissions"
install
exits 1
prints "The HotsockInstallerPermissions stack in us-west-2 is UPDATE_IN_PROGRESS."
changes_nothing

start "a role no stack manages is reported"
echo "None" >"$FAKE_AWS_STATE/role-tag"
install
exits 1
prints "no CloudFormation stack that manages it could be found"
changes_nothing

start "a failed install shows why, down to the nested stack's resource"
echo "$PERMISSIONS_ID" >"$FAKE_AWS_STATE/role-tag"
with_permissions_stack "$EXTERNAL_ID"
printf 'CREATE_IN_PROGRESS\nROLLBACK_IN_PROGRESS\n' >"$FAKE_AWS_STATE/plan.create.Hotsock"
nested="arn:aws:cloudformation:us-east-1:111111111111:stack/Hotsock-Database-ABC/99999999-2222-3333-4444-555555555555"
{
  printf 'Licenser\tCustom::Licenser\tLicenser\tReceived response status [FAILED] from custom resource. Message returned: licensing failed: The install token has expired. Get a new install command at https://licensing.hotsock.io/install\n'
  printf 'Database\tAWS::CloudFormation::Stack\t%s\tEmbedded stack %s was not successfully created: The following resource(s) failed to create: [MainTable].\n' "$nested" "$nested"
  printf 'Http\tAWS::CloudFormation::Stack\tNone\tResource creation cancelled\n'
  printf 'Hotsock\tAWS::CloudFormation::Stack\tarn:aws:cloudformation:us-east-1:111111111111:stack/Hotsock/11111111-2222-3333-4444-555555555555\tThe following resource(s) failed to create: [Licenser, Database, Http]. Rollback requested by user.\n'
} >"$FAKE_AWS_STATE/failures.Hotsock"
printf 'MainTable\tAWS::DynamoDB::Table\tNone\tResource handler returned message: "Table limit exceeded"\n' >"$FAKE_AWS_STATE/failures.Hotsock-Database-ABC"
install
exits 1
prints "Error: Installing Hotsock failed (ROLLBACK_IN_PROGRESS):"
prints "  Licenser: Received response status [FAILED] from custom resource. Message returned: licensing failed: The install token has expired."
prints "    MainTable: Resource handler returned message: \"Table limit exceeded\""
never_prints "Http: Resource creation cancelled"
never_prints "Hotsock is installed."
prints "get a new command at https://licensing.hotsock.io/install"

start "the stack left by a failed install is replaced"
echo "$PERMISSIONS_ID" >"$FAKE_AWS_STATE/role-tag"
with_permissions_stack "$EXTERNAL_ID"
printf 'ROLLBACK_IN_PROGRESS\nROLLBACK_COMPLETE\n' >"$FAKE_AWS_STATE/status.Hotsock"
install
exits 0
prints "Removing the Hotsock stack left by an earlier install that failed."
calls_aws "delete-stack --stack-name Hotsock"
calls_aws "create-stack --stack-name Hotsock "
prints "Hotsock is installed."

start "an install that's already running is followed"
echo "$PERMISSIONS_ID" >"$FAKE_AWS_STATE/role-tag"
with_permissions_stack "$EXTERNAL_ID"
printf 'CREATE_IN_PROGRESS\nCREATE_IN_PROGRESS\nCREATE_COMPLETE\n' >"$FAKE_AWS_STATE/status.Hotsock"
install
exits 0
prints "already being created"
prints "Hotsock is installed."
changes_nothing

start "an installed stack is left alone"
echo "$PERMISSIONS_ID" >"$FAKE_AWS_STATE/role-tag"
with_permissions_stack "$EXTERNAL_ID"
echo "UPDATE_COMPLETE" >"$FAKE_AWS_STATE/status.Hotsock"
install
exits 0
prints "Hotsock is already installed in the Hotsock stack in us-east-1"
changes_nothing

start "a dry run changes nothing and keeps the token to itself"
install --dry-run
exits 0
prints "Would run: aws cloudformation --region us-east-1 create-stack --stack-name HotsockInstallerPermissions "
prints "ParameterKey=ExternalIdParameter,ParameterValue=$EXTERNAL_ID"
prints "Would connect AWS account 111111111111 in us-east-1 at https://licensing.hotsock.io/api/aws_accounts/connect."
prints "Would run: aws cloudformation --region us-east-1 create-stack --stack-name Hotsock "
prints "Dry run complete. Nothing was created or changed."
never_prints "$TOKEN"
changes_nothing

start "GovCloud uses its own templates and partition"
install --region us-gov-west-1 --dry-run
exits 0
prints "https://hotsock-stack-templates-us-gov-west-1.s3.us-gov-west-1.amazonaws.com/installer-permissions.yml"
prints "https://hotsock-stack-templates-us-gov-west-1.s3.us-gov-west-1.amazonaws.com/hotsock-v1.x.yml"

start "arguments are checked before anything runs"
run --region us-east-1 --external-id "$EXTERNAL_ID"
exits 1
prints "Pass --token."
run --region "us-east-1; rm -rf /" --external-id "$EXTERNAL_ID" --token "$TOKEN"
exits 1
prints "isn't an AWS region"
run --region us-east-1 --external-id 'x$(id)' --token "$TOKEN"
exits 1
prints "--external-id isn't valid"
run --region us-east-1 --external-id "$EXTERNAL_ID" --token
exits 1
prints "--token needs a value."
run --region us-east-1 --external-id "$EXTERNAL_ID" --token "$TOKEN" --nope
exits 1
prints "Unknown option: --nope"
run --help
exits 0
prints "Usage: install.sh --region REGION --external-id ID --token TOKEN"
[ ! -s "$FAKE_AWS_STATE/calls" ] || not_ok "AWS was called with bad arguments"

start "piped to bash, as the install command runs it"
output="$(PATH="$here/bin:$PATH" HOTSOCK_INSTALL_POLL_SECONDS=0 bash -s -- --region us-east-1 --external-id "$EXTERNAL_ID" --token "$TOKEN" <"$script" 2>&1)"
status=$?
calls="$(cat "$FAKE_AWS_STATE/calls")"
exits 0
prints "Hotsock is installed."

if [ "$failures" -gt 0 ]; then
  printf '\n%s failed\n' "$failures"
  exit 1
fi
echo "ok"

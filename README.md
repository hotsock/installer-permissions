# Hotsock Installer Permissions

This repository contains the permissions CloudFormation template used [during Hotsock installation](https://www.hotsock.io/docs/installation/initial-setup/#installer-permissions-stack).

It is provided here for easy auditability and change history.

## Installing

Your install command at [licensing.hotsock.io/install](https://licensing.hotsock.io/install) runs [install.sh](./install.sh) from this repository in your AWS account, with your credentials:

```
curl -fsSL https://raw.githubusercontent.com/hotsock/installer-permissions/main/install.sh | bash -s -- \
  --region us-east-1 \
  --external-id hsx_... \
  --token hst_...
```

It creates a stack from [installer-permissions.yml](./installer-permissions.yml) the first time it runs in an AWS account, connects the AWS account to your Hotsock account (verifying `HotsockLicensingRole` with your external ID), and then creates the Hotsock stack with CloudFormation as `HotsockInstallerRole`. Hotsock gets no access to install or change anything in your account. Add `--dry-run` to see what it would do, or `--help` for its options.

- `--external-id` is your Hotsock account's external ID. `HotsockLicensingRole` and `HotsockSupportRole` can only be assumed with it, so they only ever act for your Hotsock account.
- `--token` is a short-lived install token that connects this AWS account to your Hotsock account before the product stack is created.

Stacks created before external IDs keep working without one. Running the install command in such an account updates the stack to require yours.

`test/install-test.sh` tests the script against a stand-in AWS CLI.

## Included Resources

When creating a stack with the [installer-permissions.yml](./installer-permissions.yml) template, the following resources will be created in your AWS account.

- **`HotsockInstallerRole`**: IAM role that allows CloudFormation to manage Hotsock installations with appropriate permissions. It grants IAM role and policy management permissions within the `/hotsock/` IAM path and grants permissions in the `HotsockMaximumPermissions` managed policy described below.
- **`HotsockSupportRole`**: IAM role that can allow Hotsock support staff to access your account to triage issues upon your request. **Access is denied by default** with an expired date condition in the assume role trust relationship, which must be set to a date in the future to grant access. When the stack has an external ID, assuming the role requires it too.
- **`HotsockLicensingRole`**: IAM role that allows Hotsock to perform licensing operations and collect usage data for installation metering. When the stack has an external ID, assuming the role requires it.
- **`HotsockMaximumPermissions`**: IAM managed policy that specifies the maximum permissions needed for Hotsock, used to grant permissions to `HotsockInstallerRole` and `HotsockSupportRole` and used as the mandatory [Permissions Boundary](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html) for all roles created by `HotsockInstallerRole`.

# Security policy

## Report a vulnerability

Do not open a public issue for a security problem.

Report it in private: open the **Security** tab of this repository and select
**Report a vulnerability**. Only Datafold's maintainers can read the report.

Include the module and version (the tag you use), what you saw, and the steps
to see it again. Do not include credentials, account ids or other secrets.

## Scope

This repository holds Terraform modules and a Helm chart that deploy Datafold
in your own cloud account. A report is in scope when the code here creates a
resource that is less secure than its documentation says.

A vulnerability in the Datafold application itself is not in scope here. Send
it to your Datafold contact.

## Supported versions

Fixes go into a new release of the module. Each module is versioned on its own;
use its newest tag.

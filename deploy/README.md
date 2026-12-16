# DeltaForge cloud deployment templates

Give your team a shared place to load files, query Delta tables and schedule the next update. Run DeltaForge in your own cloud account. Each template sets up the web console, catalog and storage, with access through your cloud identity service.

| Cloud | Language | Start here |
| --- | --- | --- |
| Microsoft Azure | Bicep | [deploy/azure](azure/README.md) |
| Amazon Web Services | CloudFormation | [deploy/aws](aws/README.md) |
| Google Cloud | Terraform | [deploy/gcp](gcp/README.md) |

`deploy/azure/licensed.json` is the compiled ARM output of `licensed.bicep`,
the one template for every DeltaForge license (the installed license sets the
tier and how many nodes run). The Azure portal's "Deploy to Azure" flow
consumes it together with `createUiDefinition.json`. `community.json` is the
same template at its old address. Do not edit the JSON by hand; it is
regenerated from the Bicep on every publish.

Install guides with the full walkthrough: https://deltaforge.org/install#cloud

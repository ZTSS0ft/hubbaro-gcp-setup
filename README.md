# Hubbaro: connect Google Cloud

This repository holds the one script that connects a Google Cloud project to [Hubbaro](https://www.hubbaro.com), and the Cloud Shell tutorial that runs it. Hubbaro's Connect page opens it in your own Cloud Shell.

It is public so you can read every command before you run it. It contains no secret, no key and no organisation id. Your organisation is confirmed at run time: the script prints a link, you approve it in Hubbaro, and only then does Hubbaro tell the script which organisation to join.

## What it creates

| What | Rights |
|---|---|
| `hubbaro-agent` service account | Read only: Viewer and Cloud Asset Viewer on each project you choose; BigQuery read in the first project (for a billing export); Billing Account Viewer on the first project's billing account only if you administer it and it pays only for your own projects (those you chose, or in that project's organisation) |
| Hubbaro agent on Cloud Run, in the first project | Runs as `hubbaro-agent`. Joins Hubbaro without a key, and an administrator approves it |
| `hubbaro-tfstate-<project>` bucket | Private, versioned, public access prevented. Only `hubbaro-agent` can read and write it |
| `hubbaro-change` service account | **No roles.** `hubbaro-agent` may act as it, which gives nothing by itself |
| Custom role `hubbaroGrantLimited` on each project, for `hubbaro-agent` | Read and set the project's IAM policy, **limited by a condition Google enforces** to these roles only: Compute Instance Admin (v1), Compute Network Admin, Compute Storage Admin, Compute Load Balancer Admin |

## How changes happen

Hubbaro changes nothing on its own. For a change someone approved in Hubbaro, and never approved by the person who asked, the agent gives `hubbaro-change` one of the roles above on one of your projects. The grant carries an end time that Google enforces, and the agent removes it when the job ends. Google refuses Owner, Editor, Project IAM Admin and every role that manages access.

## Recommended

If your projects are in a Google Cloud organisation, turn on the **Domain restricted sharing** policy (`iam.allowedPolicyMemberDomains`). Google then refuses any role given to an account outside your organisation.

## What you need

Owner on the projects, or Project IAM Admin with Service Account Admin, Role Administrator, Cloud Run Admin and Storage Admin.

## Running it by hand

```bash
HUBBARO_PROJECTS=<project-id>[,<more>] bash setup.sh
```

## Removing it

The script prints the exact commands at the end. In short: delete the Cloud Run service `hubbaro-agent`, the bucket, the custom role `hubbaroGrantLimited` in each project, and the two service accounts.

## Licence

Copyright (c) 2026 Zerotracksoftware Ltd. All rights reserved. See [LICENSE](LICENSE).

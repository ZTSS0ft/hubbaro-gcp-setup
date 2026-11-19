# Connect Google Cloud to Hubbaro

## Choose your project

Choose the project Hubbaro should connect to. The Hubbaro agent runs in this project.

<walkthrough-project-setup></walkthrough-project-setup>

This takes about five minutes. You need to be an Owner of the project, or have the roles listed in the README.

## Run the setup

Press the **Run** button on the command below. Cloud Shell runs it in your own account.

```bash
HUBBARO_PROJECTS={{project-id}} bash setup.sh
```

The script first prints a link. Open it, signed in to Hubbaro, and press **Approve connecting**. The script then creates:

- a read-only service account for the agent;
- the Hubbaro agent on Cloud Run;
- a private bucket for Terraform state;
- a change account that has no roles until someone approves a change in Hubbaro.

Nothing is typed, and no credential is sent to Hubbaro.

## Approve the agent

When the script says **Done**, go back to Hubbaro. The agent asks to join your organisation at the top of the Connect page. Approve it there.

Within a few minutes the "Google Cloud in one step" card reads **Connected**.

<walkthrough-conclusion-trophy></walkthrough-conclusion-trophy>

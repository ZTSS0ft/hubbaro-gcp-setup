#!/usr/bin/env bash
#
# Hubbaro - connect Google Cloud in one step.
#
# Run in YOUR OWN Cloud Shell (the tutorial beside this file has a Run button). Read it first if you like: every
# command it runs is below, and none of them sends Hubbaro a credential. Nothing in this file is secret.
#
# HOW IT KNOWS YOUR HUBBARO ORGANISATION. It asks Hubbaro for a short link and prints it. You open the link, signed
# in to Hubbaro, and approve. Only then does Hubbaro tell this script your organisation and a join code that lets the
# agent ASK to join (it gives no access; an administrator still approves the agent). The link lasts 15 minutes.
#
# WHAT THIS CREATES, and nothing else:
#   - hubbaro-agent: a service account that can READ the projects you choose (Viewer, Cloud Asset Viewer; BigQuery
#     read in the first project, for a billing export), and your billing account if you are allowed to give that;
#   - the Hubbaro agent on Cloud Run in the first project, running as hubbaro-agent. It joins Hubbaro WITHOUT A KEY:
#     it proves its project with Google's own signed token, and an administrator approves it in Hubbaro;
#   - a private bucket for Terraform state (uniform access, versioning, public access prevented). Only hubbaro-agent
#     can read and write it;
#   - hubbaro-change: a service account with NO ROLES. hubbaro-agent may act as it, which gives nothing by itself;
#   - on each project, the custom role "Hubbaro grant (limited)" for hubbaro-agent: read and set the project's IAM
#     policy, WITH A CONDITION Google enforces - it may add or remove bindings of the roles in ROLES below only.
#     So it can never give Owner, Editor, Project IAM Admin or any role that manages access.
#
# HOW CHANGES HAPPEN. Only for a job someone in Hubbaro approved, and never approved by the person who asked: the agent
# then gives hubbaro-change ONE of those roles on ONE of your projects, with an end time Google enforces, and removes it
# when the job ends. Terraform runs as hubbaro-change for that job only.
#
# We recommend Google's Domain restricted sharing policy (iam.allowedPolicyMemberDomains) if your projects are in an
# organisation: Google then refuses any role given to an account outside your organisation.
#
# TO REMOVE IT ALL: the commands are printed at the end.
#
# You need: permission to create service accounts, custom roles and Cloud Run services, and to set IAM policy, in the
# projects you choose (Owner, or Project IAM Admin with Service Account Admin, Role Administrator, Cloud Run Admin and
# Storage Admin). Billing Account Viewer is given only if you administer the billing account; otherwise it is skipped.

set -euo pipefail

HUBBARO_API="${HUBBARO_API:-https://api.hubbaro.com}"
ROLES="roles/compute.instanceAdmin.v1 roles/compute.loadBalancerAdmin roles/compute.networkAdmin roles/compute.storageAdmin"
REGION="${REGION:-us-central1}"
GRANT_ROLE="hubbaroGrantLimited"

say() { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
json() {
  python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
print(d.get(sys.argv[1]) or "")' "$1"
}

# ---- which projects ------------------------------------------------------------------------------------------------
# The project chosen in the tutorial (or Cloud Shell's), unless HUBBARO_PROJECTS names several (comma separated, the
# first runs the agent).
PROJECTS="${HUBBARO_PROJECTS:-${GOOGLE_CLOUD_PROJECT:-$(gcloud config get-value project 2>/dev/null || true)}}"
if [ -z "${PROJECTS}" ]; then
  say "Choose the project Hubbaro should connect to:"
  mapfile -t LIST < <(gcloud projects list --format='value(projectId)' --sort-by=projectId --limit=50)
  [ "${#LIST[@]}" -gt 0 ] || { say "You can see no projects. Open Cloud Shell from the project you want to connect."; exit 1; }
  for i in "${!LIST[@]}"; do say "  $((i + 1)). ${LIST[$i]}"; done
  read -r -p "Number: " PICK
  PROJECTS="${LIST[$((PICK - 1))]}"
fi
IFS=',' read -r -a PROJECT_LIST <<< "${PROJECTS}"
HOST="${PROJECT_LIST[0]}"
for P in "${PROJECT_LIST[@]}"; do
  [[ "${P}" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || { say "\"${P}\" is not a project id."; exit 1; }
done

# ---- which Hubbaro organisation: approved by you, in Hubbaro --------------------------------------------------------
if [ -z "${HUBBARO_ORG:-}" ] || [ -z "${HUBBARO_JOIN_CODE:-}" ]; then
  ACCOUNT="$(gcloud config get-value account 2>/dev/null || true)"
  CLAIM="$(curl -fsS -X POST "${HUBBARO_API}/gcp/one-connection/claims" -H 'Content-Type: application/json' \
    -d "{\"project\": \"${HOST}\", \"account\": \"${ACCOUNT}\"}")" \
    || { say "Hubbaro could not be reached at ${HUBBARO_API}. Check Cloud Shell has internet access, then run again."; exit 1; }
  CLAIM_ID="$(printf '%s' "${CLAIM}" | json claim_id)"
  DEVICE_SECRET="$(printf '%s' "${CLAIM}" | json device_secret)"
  APPROVE_URL="$(printf '%s' "${CLAIM}" | json approve_url)"
  step "Approve this in Hubbaro"
  say "Open this link, signed in to Hubbaro, and press Approve connecting:"
  say
  say "  ${APPROVE_URL}"
  say
  say "Waiting for your approval (up to 15 minutes)..."
  STATE=waiting
  GOT=""
  for _ in $(seq 1 180); do
    sleep 5
    GOT="$(curl -fsS -X POST "${HUBBARO_API}/gcp/one-connection/claims/${CLAIM_ID}/poll" \
      -H 'Content-Type: application/json' -d "{\"device_secret\": \"${DEVICE_SECRET}\"}" || true)"
    STATE="$(printf '%s' "${GOT}" | json state)"
    [ "${STATE}" = "waiting" ] || [ -z "${STATE}" ] || break
  done
  if [ "${STATE}" != "approved" ]; then
    say "Not approved (${STATE:-no answer}). Nothing was created. Run the tutorial again to start over."
    exit 1
  fi
  HUBBARO_ORG="$(printf '%s' "${GOT}" | json org)"
  HUBBARO_JOIN_CODE="$(printf '%s' "${GOT}" | json join_code)"
  AGENT_IMAGE="${AGENT_IMAGE:-$(printf '%s' "${GOT}" | json image)}"
  unset DEVICE_SECRET GOT CLAIM
  say "Approved for your Hubbaro organisation."
fi
[ -n "${AGENT_IMAGE:-}" ] || { say "Hubbaro did not name the agent image. Run the tutorial again."; exit 1; }

AGENT_SA="hubbaro-agent@${HOST}.iam.gserviceaccount.com"
CHANGE_SA="hubbaro-change@${HOST}.iam.gserviceaccount.com"
BUCKET="${HUBBARO_STATE_BUCKET:-hubbaro-tfstate-${HOST}}"

say
say "Hubbaro will connect: ${PROJECT_LIST[*]}"
say "The agent runs in ${HOST} (${REGION}) as ${AGENT_SA}, read-only."
say "Changes: only per approved job, as ${CHANGE_SA}, which starts with no roles."

step "Turning on the services the agent uses (in ${HOST})"
gcloud services enable run.googleapis.com iam.googleapis.com iamcredentials.googleapis.com \
  cloudresourcemanager.googleapis.com storage.googleapis.com cloudasset.googleapis.com compute.googleapis.com \
  --project "${HOST}" >/dev/null 2>&1 || say "  (some were not turned on - continuing; most projects have them)"

step "Creating the two service accounts"
gcloud iam service-accounts create hubbaro-agent --project "${HOST}" \
  --display-name "Hubbaro agent (read-only)" >/dev/null 2>&1 || say "  hubbaro-agent already exists - reusing it"
gcloud iam service-accounts create hubbaro-change --project "${HOST}" \
  --display-name "Hubbaro changes (no roles; used only per approved job)" >/dev/null 2>&1 \
  || say "  hubbaro-change already exists - reusing it"
# THE AGENT MAY ACT AS hubbaro-change (which has no roles until a job is approved) AND AS ITSELF (so Terraform keeps
# its state as the agent while it changes things as hubbaro-change). Nothing else.
gcloud iam service-accounts add-iam-policy-binding "${CHANGE_SA}" --project "${HOST}" \
  --member "serviceAccount:${AGENT_SA}" --role roles/iam.serviceAccountTokenCreator --condition=None --quiet >/dev/null
gcloud iam service-accounts add-iam-policy-binding "${AGENT_SA}" --project "${HOST}" \
  --member "serviceAccount:${AGENT_SA}" --role roles/iam.serviceAccountTokenCreator --condition=None --quiet >/dev/null

ROLE_LIST=""
for R in ${ROLES}; do ROLE_LIST="${ROLE_LIST:+${ROLE_LIST}, }'${R}'"; done
# NETWORK RULES ON ONE MACHINE (3 Dec 2026): each project's own narrow role (core/gcp_one_connection.network_rules_role),
# so a network rule job is given only firewall rules and the machine's tags.
NETWORK_ROLE_ID="hubbaroNetworkRules"
NETWORK_PERMISSIONS="compute.firewalls.create,compute.firewalls.delete,compute.firewalls.get,compute.firewalls.list,compute.firewalls.update,compute.networks.get,compute.networks.updatePolicy,compute.instances.get,compute.instances.setTags,compute.globalOperations.get,compute.zoneOperations.get"
for P in "${PROJECT_LIST[@]}"; do ROLE_LIST="${ROLE_LIST}, 'projects/${P}/roles/${NETWORK_ROLE_ID}'"; done
COND_FILE="$(mktemp)"
trap 'rm -f "${COND_FILE}"' EXIT
cat > "${COND_FILE}" <<EOF
title: hubbaro-grants-limited
description: Hubbaro may add or remove bindings of these roles only, for approved jobs.
expression: api.getAttribute('iam.googleapis.com/modifiedGrantsByRole', []).hasOnly([${ROLE_LIST}])
EOF

for P in "${PROJECT_LIST[@]}"; do
  step "Project ${P}"
  for R in roles/viewer roles/cloudasset.viewer; do
    gcloud projects add-iam-policy-binding "${P}" --member "serviceAccount:${AGENT_SA}" --role "${R}" \
      --condition=None --quiet >/dev/null
    say "  read: ${R}"
  done
  if gcloud iam roles describe "${NETWORK_ROLE_ID}" --project "${P}" >/dev/null 2>&1; then
    gcloud iam roles update "${NETWORK_ROLE_ID}" --project "${P}" --quiet --permissions "${NETWORK_PERMISSIONS}" >/dev/null
  else
    gcloud iam roles create "${NETWORK_ROLE_ID}" --project "${P}" --title "Hubbaro network rules (one machine)" --stage GA \
      --description "Given to hubbaro-change for one approved network rule job: firewall rules and one machine's tags." \
      --permissions "${NETWORK_PERMISSIONS}" >/dev/null
  fi
  say "  network rules role: ${NETWORK_ROLE_ID} (given only for an approved job)"
  if gcloud iam roles describe "${GRANT_ROLE}" --project "${P}" >/dev/null 2>&1; then
    gcloud iam roles update "${GRANT_ROLE}" --project "${P}" --quiet \
      --permissions resourcemanager.projects.getIamPolicy,resourcemanager.projects.setIamPolicy >/dev/null
  else
    gcloud iam roles create "${GRANT_ROLE}" --project "${P}" --title "Hubbaro grant (limited)" --stage GA \
      --description "Lets the Hubbaro agent add and remove time-limited bindings of a fixed list of roles." \
      --permissions resourcemanager.projects.getIamPolicy,resourcemanager.projects.setIamPolicy >/dev/null
  fi
  gcloud projects add-iam-policy-binding "${P}" --member "serviceAccount:${AGENT_SA}" \
    --role "projects/${P}/roles/${GRANT_ROLE}" --condition-from-file "${COND_FILE}" --quiet >/dev/null
  say "  per-job grants: limited by Google to ${ROLES}"
done

step "BigQuery read in ${HOST} (for a billing export, if you have one)"
for R in roles/bigquery.dataViewer roles/bigquery.jobUser; do
  gcloud projects add-iam-policy-binding "${HOST}" --member "serviceAccount:${AGENT_SA}" --role "${R}" \
    --condition=None --quiet >/dev/null
  say "  read: ${R}"
done

step "Terraform state bucket gs://${BUCKET}"
if ! gcloud storage buckets describe "gs://${BUCKET}" --project "${HOST}" >/dev/null 2>&1; then
  gcloud storage buckets create "gs://${BUCKET}" --project "${HOST}" --location "${REGION}" \
    --uniform-bucket-level-access --public-access-prevention >/dev/null
fi
gcloud storage buckets update "gs://${BUCKET}" --versioning >/dev/null
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" --member "serviceAccount:${AGENT_SA}" \
  --role roles/storage.objectAdmin >/dev/null
say "  private; only ${AGENT_SA} can read and write it"

step "Billing (read-only)"
BILLING="$(gcloud billing projects describe "${HOST}" --format='value(billingAccountName)' 2>/dev/null \
  | sed 's#billingAccounts/##' || true)"
BILLING_READ=false
if [ -n "${BILLING}" ] && gcloud billing accounts add-iam-policy-binding "${BILLING}" \
     --member "serviceAccount:${AGENT_SA}" --role roles/billing.viewer >/dev/null 2>&1; then
  BILLING_READ=true
  say "  Billing Account Viewer on ${BILLING}"
else
  say "  Skipped: you do not administer the billing account. Hubbaro's Connect page shows who can add it later."
fi

# CLOUD RUNS (3 Dec 2026, claude/integrations-in-the-cloud-plan.md decision 2; relay/integration_run_start.py): each
# integration pipeline run is one execution of this Cloud Run job, never the agent itself. The job runs as its own
# account, which can only read its job and write its result in its own bucket. The agent may update and run THIS job
# only (to move it to its own image digest, then run it) and act as that one account. No retries; 24 hours at most.
step "Cloud runs (integration pipelines in ${HOST})"
RUN_SA="hubbaro-run@${HOST}.iam.gserviceaccount.com"
RUNS_BUCKET="${HUBBARO_RUNS_BUCKET:-hubbaro-runs-${HOST}}"
RUN_JOB="hubbaro-integration-run"
gcloud iam service-accounts create hubbaro-run --project "${HOST}" \
  --display-name "Hubbaro cloud runs (its own bucket only)" >/dev/null 2>&1 || say "  hubbaro-run already exists - reusing it"
LIFECYCLE_FILE="$(mktemp)"
printf '%s' '{"rule": [{"action": {"type": "Delete"}, "condition": {"age": 30}}]}' > "${LIFECYCLE_FILE}"
if ! gcloud storage buckets describe "gs://${RUNS_BUCKET}" --project "${HOST}" >/dev/null 2>&1; then
  gcloud storage buckets create "gs://${RUNS_BUCKET}" --project "${HOST}" --location "${REGION}" \
    --uniform-bucket-level-access --public-access-prevention >/dev/null
fi
gcloud storage buckets update "gs://${RUNS_BUCKET}" --lifecycle-file "${LIFECYCLE_FILE}" >/dev/null
rm -f "${LIFECYCLE_FILE}"
for M in "${AGENT_SA}" "${RUN_SA}"; do
  for R in roles/storage.objectViewer roles/storage.objectCreator; do
    gcloud storage buckets add-iam-policy-binding "gs://${RUNS_BUCKET}" --member "serviceAccount:${M}" --role "${R}" >/dev/null
  done
done
gcloud run jobs deploy "${RUN_JOB}" --project "${HOST}" --region "${REGION}" --image "${AGENT_IMAGE}" \
  --service-account "${RUN_SA}" --command python3 --args=-m,relay.integration_job \
  --max-retries 0 --task-timeout 86400s --tasks 1 --cpu 1 --memory 2Gi \
  --labels managed-by=hubbaro,hubbaro-purpose=integration-runs --quiet >/dev/null
gcloud run jobs add-iam-policy-binding "${RUN_JOB}" --project "${HOST}" --region "${REGION}" \
  --member "serviceAccount:${AGENT_SA}" --role roles/run.developer --quiet >/dev/null
gcloud iam service-accounts add-iam-policy-binding "${RUN_SA}" --project "${HOST}" \
  --member "serviceAccount:${AGENT_SA}" --role roles/iam.serviceAccountUser --condition=None --quiet >/dev/null
say "  job ${RUN_JOB} runs as ${RUN_SA}; files in gs://${RUNS_BUCKET} (kept 30 days)"

step "Starting the agent"
JOINED_ROLES="$(printf '%s' "${ROLES}" | tr ' ' ',')"
JOINED_PROJECTS="$(IFS=','; printf '%s' "${PROJECT_LIST[*]}")"
# 1 CPU AND 2 GiB, ONE COPY (30 Nov 2026): the agent runs Terraform, which needs the memory (Cloud Run's default of
# 512 MiB is too little); one copy, because a second would join Hubbaro as a second agent.
gcloud run deploy hubbaro-agent --project "${HOST}" --region "${REGION}" --image "${AGENT_IMAGE}" \
  --service-account "${AGENT_SA}" --no-allow-unauthenticated --min-instances=1 --no-cpu-throttling --quiet \
  --cpu 1 --memory 2Gi --max-instances 1 \
  --set-env-vars "^@^CLOUD_PROVIDER=gcp@GCP_PROJECT_ID=${HOST}@SAAS_API_BASE_URL=${HUBBARO_API}@RELAY_TENANT_ID=${HUBBARO_ORG}@ENABLE_EXECUTION=true@HUBBARO_JOIN_CODE=${HUBBARO_JOIN_CODE}@HUBBARO_GCP_ONE_CONNECTION=true@HUBBARO_GCP_HOST_PROJECT=${HOST}@HUBBARO_GCP_PROJECTS=${JOINED_PROJECTS}@HUBBARO_GCP_AGENT_ACCOUNT=${AGENT_SA}@HUBBARO_GCP_CHANGE_ACCOUNT=${CHANGE_SA}@HUBBARO_GCP_ROLES=${JOINED_ROLES}@HUBBARO_GCP_STATE_BUCKET=${BUCKET}@HUBBARO_GCP_BILLING_ACCOUNT=${BILLING}@HUBBARO_GCP_BILLING_READ=${BILLING_READ}@HUBBARO_GCP_REGION=${REGION}@HUBBARO_RUN_JOB=projects/${HOST}/locations/${REGION}/jobs/${RUN_JOB}@HUBBARO_RUNS_BUCKET=${RUNS_BUCKET}" \
  >/dev/null
# THE AGENT KEEPS ITSELF ON HUBBARO'S LIVE RELEASE (24 Nov 2026): it may change only its own Cloud Run service (to run
# each release's signed image digest) and run as its own account - nothing else in the project.
gcloud run services add-iam-policy-binding hubbaro-agent --project "${HOST}" --region "${REGION}" \
  --member "serviceAccount:${AGENT_SA}" --role roles/run.developer --quiet >/dev/null
gcloud iam service-accounts add-iam-policy-binding "${AGENT_SA}" --project "${HOST}" \
  --member "serviceAccount:${AGENT_SA}" --role roles/iam.serviceAccountUser --condition=None --quiet >/dev/null
say "  the agent may update only its own Cloud Run service, to stay on Hubbaro's live release"

step "Done"
say "The agent is asking to join your Hubbaro organisation. Approve it on the Connect page (or ask Hubbaro AI)."
say "It then tells Hubbaro what was created here. Nothing to copy back."
say
say "To remove everything later:"
say "  gcloud run services delete hubbaro-agent --project ${HOST} --region ${REGION}"
say "  gcloud storage rm -r gs://${BUCKET}"
say "  gcloud run jobs delete ${RUN_JOB} --project ${HOST} --region ${REGION}"
say "  gcloud storage rm -r gs://${RUNS_BUCKET}"
for P in "${PROJECT_LIST[@]}"; do
  for R in roles/viewer roles/cloudasset.viewer "projects/${P}/roles/${GRANT_ROLE}"; do
    say "  gcloud projects remove-iam-policy-binding ${P} --member serviceAccount:${AGENT_SA} --role ${R} --all"
  done
  say "  gcloud iam roles delete ${GRANT_ROLE} --project ${P}"
done
say "  gcloud iam service-accounts delete ${RUN_SA} --project ${HOST}"
say "  gcloud iam service-accounts delete ${CHANGE_SA} --project ${HOST}"
say "  gcloud iam service-accounts delete ${AGENT_SA} --project ${HOST}"

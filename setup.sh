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
#     read in the first project, for a billing export), and your billing account if you are allowed to give that and
#     it pays only for your own projects;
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
# INTEGRATION PIPELINES THAT RUN HERE, AND THEIR SECRETS (3 Dec 2026), OFF BY DEFAULT. Set RUN_SECRETS=yes before
# running this and hubbaro-run (the account each pipeline run uses) may read secrets whose names start with
# integrate- in the first project - read only, with a condition Google enforces - and nothing else in Secret Manager.
# Without it a run reads no secrets. That default job has no network attachment: it reaches public addresses only.
#
# TWO ISOLATED RUNNERS, EACH OFF BY DEFAULT (3 Dec 2026): RUN_INTERNAL=yes (with RUN_NETWORK and RUN_SUBNET) adds a
# runner inside your VPC; RUN_EXTERNAL=yes adds a runner for outside addresses only; RUN_TRIGGERS=yes lets files
# arriving in a bucket you pick start a pipeline. See "TWO ISOLATED RUNNERS" below for exactly what each creates.
#
# SERVER SCRIPTS, OFF BY DEFAULT (21 Dec 2026): set SERVER_SCRIPTS=yes and Run on machines may run an approved bash or
# PowerShell script on ONE of your machines no Hubbaro agent reaches, through Google's own OS Config agent (never SSH).
# It adds, in each chosen project, the custom role "Hubbaro server scripts" (OS policy assignments, their reports, and
# setting a machine's labels) and turns on the OS Config API. hubbaro-change is given that role only for a job someone
# other than the asker approved, with an end time Google enforces; the job's policy names that one machine.
#
# We recommend Google's Domain restricted sharing policy (iam.allowedPolicyMemberDomains) if your projects are in an
# organisation: Google then refuses any role given to an account outside your organisation.
#
# TO REMOVE IT ALL: the commands are printed at the end.
#
# You need: permission to create service accounts, custom roles and Cloud Run services, and to set IAM policy, in the
# projects you choose (Owner, or Project IAM Admin with Service Account Admin, Role Administrator, Cloud Run Admin and
# Storage Admin). Billing Account Viewer is given only on the billing account linked to the first project, only if you
# administer it, and only if every project it pays for is one you chose or is in that project's own organisation;
# otherwise it is skipped.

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

# THE AGENT IMAGE IS HUBBARO'S, SO HUBBARO LETS THIS PROJECT READ IT (26 Dec 2026). Cloud Run pulls the image as this
# project's Cloud Run service agent, so that account and hubbaro-agent are given READ ONLY on Hubbaro's one agent image
# repository - by Hubbaro, the moment you ask, with the join code your approval gave this script (it holds for this
# one project only). Nothing in your project changes for this.
step "Letting this project read the Hubbaro agent image"
HOST_NUMBER="$(gcloud projects describe "${HOST}" --format='value(projectNumber)')"
IMAGE_ACCESS="$(curl -sS -o /dev/null -w '%{http_code}' -X POST "${HUBBARO_API}/gcp/one-connection/image-access" \
  -H 'Content-Type: application/json' \
  -d "{\"org\": \"${HUBBARO_ORG}\", \"join_code\": \"${HUBBARO_JOIN_CODE}\", \"project\": \"${HOST}\", \"project_number\": \"${HOST_NUMBER}\"}" \
  || true)"
if [ "${IMAGE_ACCESS}" = "200" ]; then
  say "  ${AGENT_SA} and this project's Cloud Run service agent may read the agent image (read only)"
else
  say "  Hubbaro did not give this project read on the agent image (answer ${IMAGE_ACCESS:-none}). Run the setup again"
  say "  from the Connect page in a few minutes; what was made so far is reused."
  exit 1
fi
# Google takes up to a few minutes to apply a new reader everywhere: the FIRST deploy of the image waits for it.
with_image_read() {
  local i err
  err="$(mktemp)"
  for i in 1 2 3 4 5 6 7 8 9; do
    if "$@" 2>"${err}"; then rm -f "${err}"; return 0; fi
    if ! grep -q -e "permission to read the image" -e "downloadArtifacts" "${err}"; then
      cat "${err}" >&2; rm -f "${err}"; return 1
    fi
    say "  waiting for Google to apply the image read (try ${i} of 9)..."
    sleep 20
  done
  cat "${err}" >&2; rm -f "${err}"; return 1
}

# CHOOSE, DON'T TYPE: run in Cloud Shell (a terminal) with none of these set, the step asks, and lists your networks and
# subnets to pick from by number. Set them before running to skip the questions.
pick() {  # pick <prompt> <items...> -> the chosen item on stdout
  local prompt="$1"; shift
  local items=("$@") i n
  [ "${#items[@]}" -gt 0 ] || return 1
  for i in "${!items[@]}"; do printf '  %s. %s\n' "$((i + 1))" "${items[$i]}" >&2; done
  read -r -p "${prompt} " n
  [[ "${n}" =~ ^[0-9]+$ ]] && [ "${n}" -ge 1 ] && [ "${n}" -le "${#items[@]}" ] || return 1
  printf '%s' "${items[$((n - 1))]}"
}
if [ -t 0 ] && [ -z "${RUN_INTERNAL:-}" ] && [ -z "${RUN_EXTERNAL:-}" ]; then
  step "Where your integration pipelines may run (you can add these later by running this again)"
  read -r -p "Run pipelines INSIDE your network, to reach private databases and addresses? [y/N] " A
  if [[ "${A}" =~ ^[Yy] ]]; then
    RUN_INTERNAL=yes
    mapfile -t NETS < <(gcloud compute networks list --project "${HOST}" --format='value(name)' 2>/dev/null)
    RUN_NETWORK="$(pick "Which network? Number:" "${NETS[@]}")" || { say "No network chosen; the internal runner is skipped."; RUN_INTERNAL=no; }
    if [ "${RUN_INTERNAL}" = "yes" ]; then
      mapfile -t SUBS < <(gcloud compute networks subnets list --project "${HOST}" --regions "${REGION}" \
        --filter="network~/networks/${RUN_NETWORK}\$" --format='value(name)' 2>/dev/null)
      RUN_SUBNET="$(pick "Which subnet in ${REGION}? Number:" "${SUBS[@]}")" \
        || { say "No subnet of ${RUN_NETWORK} in ${REGION} was chosen; the internal runner is skipped."; RUN_INTERNAL=no; }
    fi
  fi
  read -r -p "Run pipelines that reach OUTSIDE addresses only (partner SFTP, SaaS APIs), kept apart from your network? [y/N] " A
  [[ "${A}" =~ ^[Yy] ]] && RUN_EXTERNAL=yes
  if [ "${RUN_INTERNAL:-no}" = "yes" ] || [ "${RUN_EXTERNAL:-no}" = "yes" ]; then
    read -r -p "Let files arriving in a bucket you pick start a pipeline? [y/N] " A
    [[ "${A}" =~ ^[Yy] ]] && RUN_TRIGGERS=yes
  fi
fi
ROLE_LIST=""
for R in ${ROLES}; do ROLE_LIST="${ROLE_LIST:+${ROLE_LIST}, }'${R}'"; done
# NETWORK RULES ON ONE MACHINE (3 Dec 2026): each project's own narrow role (core/gcp_one_connection.network_rules_role),
# so a network rule job is given only firewall rules and the machine's tags.
NETWORK_ROLE_ID="hubbaroNetworkRules"
NETWORK_PERMISSIONS="compute.firewalls.create,compute.firewalls.delete,compute.firewalls.get,compute.firewalls.list,compute.firewalls.update,compute.networks.get,compute.networks.updatePolicy,compute.instances.get,compute.instances.setTags,compute.globalOperations.get,compute.zoneOperations.get"
for P in "${PROJECT_LIST[@]}"; do ROLE_LIST="${ROLE_LIST}, 'projects/${P}/roles/${NETWORK_ROLE_ID}'"; done
# THE INTERNAL RUNNER'S DATA ROLES (3 Dec 2026, core/runner_data_access.py, relay/runner_data_gcp.py), only with
# RUN_INTERNAL=yes: the agent may also add these DATA roles - each later given to hubbaro-run-internal ONLY, on ONE
# resource (an IAM condition naming it) and with an end time Google enforces, after a person other than the asker
# approved the exact plan in Hubbaro. Google refuses any other role.
# SERVER SCRIPTS (21 Dec 2026, core/cloud_script_route.py), only with SERVER_SCRIPTS=yes: each project's own role, so a
# script job is given an OS policy assignment for its one machine, its report and that machine's label - nothing else.
SCRIPTS_ROLE_ID="hubbaroServerScripts"
SCRIPTS_PERMISSIONS="osconfig.osPolicyAssignments.create,osconfig.osPolicyAssignments.delete,osconfig.osPolicyAssignments.get,osconfig.osPolicyAssignmentReports.get,compute.instances.get,compute.instances.setLabels,compute.zoneOperations.get"
if [ -z "${SERVER_SCRIPTS:-}" ] && [ -t 0 ]; then
  read -r -p "Let approved jobs run a script on a machine no Hubbaro agent reaches, through Google's OS Config agent? [y/N] " A
  [[ "${A}" =~ ^[Yy] ]] && SERVER_SCRIPTS=yes
fi
SERVER_SCRIPTS_ON=false
if [ "${SERVER_SCRIPTS:-no}" = "yes" ]; then
  SERVER_SCRIPTS_ON=true
  for P in "${PROJECT_LIST[@]}"; do ROLE_LIST="${ROLE_LIST}, 'projects/${P}/roles/${SCRIPTS_ROLE_ID}'"; done
fi
RUN_DATA_ROLES="roles/storage.objectViewer roles/storage.objectUser roles/cloudsql.client roles/cloudsql.instanceUser"
if [ "${RUN_INTERNAL:-no}" = "yes" ]; then
  for R in ${RUN_DATA_ROLES}; do ROLE_LIST="${ROLE_LIST}, '${R}'"; done
fi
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
  if [ "${SERVER_SCRIPTS_ON}" = "true" ]; then
    gcloud services enable osconfig.googleapis.com --project "${P}" >/dev/null 2>&1 \
      || say "  (the OS Config API was not turned on in ${P}; scripts there will say so)"
    if gcloud iam roles describe "${SCRIPTS_ROLE_ID}" --project "${P}" >/dev/null 2>&1; then
      gcloud iam roles update "${SCRIPTS_ROLE_ID}" --project "${P}" --quiet --permissions "${SCRIPTS_PERMISSIONS}" >/dev/null
    else
      gcloud iam roles create "${SCRIPTS_ROLE_ID}" --project "${P}" --title "Hubbaro server scripts (one machine)" --stage GA \
        --description "Given to hubbaro-change for one approved script job: an OS policy assignment for one machine, its report and that machine's label." \
        --permissions "${SCRIPTS_PERMISSIONS}" >/dev/null
    fi
    say "  server scripts role: ${SCRIPTS_ROLE_ID} (given only for an approved job)"
  fi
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
# ONLY A BILLING ACCOUNT THAT IS YOURS (26 Dec 2026). Billing Account Viewer shows the costs of EVERY project a billing
# account pays for, so it is given only on the billing account linked to ${HOST}, and only when every project that
# account pays for is one you chose here or is in ${HOST}'s own Google Cloud organisation. A billing account that also
# pays for projects outside both (a reseller's, a parent company's, a supplier's) is never given - even when you
# administer it - because the agent would then see those other projects' costs.
BILLING="$(gcloud billing projects describe "${HOST}" --format='value(billingAccountName)' 2>/dev/null \
  | sed 's#billingAccounts/##' || true)"
BILLING_READ=false
org_of() {  # org_of <project> -> its organisation id, or nothing
  gcloud projects get-ancestors "$1" --format='csv[no-heading](type,id)' 2>/dev/null \
    | awk -F, '$1 == "organization" { print $2 }' || true
}
billing_is_yours() {  # billing_is_yours <billing account>: every project it pays for is chosen, or in HOST's organisation
  local acct="$1" linked p host_org
  linked="$(gcloud billing projects list --billing-account "${acct}" --format='value(projectId)' 2>/dev/null)" || return 1
  [ -n "${linked}" ] || return 1
  host_org="$(org_of "${HOST}")"
  while IFS= read -r p; do
    [ -n "${p}" ] || continue
    case ",${PROJECTS}," in *",${p},"*) continue ;; esac
    [ -n "${host_org}" ] && [ "$(org_of "${p}")" = "${host_org}" ] && continue
    return 1
  done <<< "${linked}"
  return 0
}
if [ -z "${BILLING}" ]; then
  say "  Skipped: ${HOST} has no billing account linked."
elif ! billing_is_yours "${BILLING}"; then
  say "  Skipped: billing account ${BILLING} also pays for projects that are neither chosen here nor in ${HOST}'s"
  say "  organisation (or you may not list what it pays for), so the agent is not given it: it would see their costs."
  say "  If those projects are yours, run this again with them in HUBBARO_PROJECTS."
  BILLING=""
elif gcloud billing accounts add-iam-policy-binding "${BILLING}" \
     --member "serviceAccount:${AGENT_SA}" --role roles/billing.viewer >/dev/null 2>&1; then
  BILLING_READ=true
  say "  Billing Account Viewer on ${BILLING} (it pays only for your projects)"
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
with_image_read gcloud run jobs deploy "${RUN_JOB}" --project "${HOST}" --region "${REGION}" --image "${AGENT_IMAGE}" \
  --service-account "${RUN_SA}" --command python3 --args=-m,relay.integration_job \
  --max-retries 0 --task-timeout 86400s --tasks 1 --cpu 1 --memory 2Gi \
  --labels managed-by=hubbaro,hubbaro-purpose=integration-runs --quiet >/dev/null
gcloud run jobs add-iam-policy-binding "${RUN_JOB}" --project "${HOST}" --region "${REGION}" \
  --member "serviceAccount:${AGENT_SA}" --role roles/run.developer --quiet >/dev/null
gcloud iam service-accounts add-iam-policy-binding "${RUN_SA}" --project "${HOST}" \
  --member "serviceAccount:${AGENT_SA}" --role roles/iam.serviceAccountUser --condition=None --quiet >/dev/null
say "  job ${RUN_JOB} runs as ${RUN_SA}; files in gs://${RUNS_BUCKET} (kept 30 days)"
RUN_SECRETS_KIND=""
if [ "${RUN_SECRETS:-no}" = "yes" ]; then
  HOST_NUMBER="$(gcloud projects describe "${HOST}" --format='value(projectNumber)')"
  SECRETS_COND_FILE="$(mktemp)"
  printf '%s' "{\"title\": \"hubbaro-integrate-secrets-only\", \"description\": \"Hubbaro cloud runs: secrets named integrate-* only\", \"expression\": \"resource.name.startsWith('projects/${HOST_NUMBER}/secrets/integrate-') && !resource.name.startsWith('projects/${HOST_NUMBER}/secrets/integrate-int-') && !resource.name.startsWith('projects/${HOST_NUMBER}/secrets/integrate-ext-')\"}" > "${SECRETS_COND_FILE}"
  gcloud projects add-iam-policy-binding "${HOST}" --member "serviceAccount:${RUN_SA}" \
    --role roles/secretmanager.secretAccessor --condition-from-file "${SECRETS_COND_FILE}" --quiet >/dev/null
  rm -f "${SECRETS_COND_FILE}"
  RUN_SECRETS_KIND="gcp"
  say "  ${RUN_SA} may read secrets named integrate-* in ${HOST} (read only)"
fi

# TWO ISOLATED RUNNERS (3 Dec 2026, Patrick 20:13 and 20:20; core.md 20261203-2014/2020/2022), EACH OFF BY DEFAULT.
#   RUN_INTERNAL=yes RUN_NETWORK=<vpc> RUN_SUBNET=<subnet in ${REGION}>: the INTERNAL runner, a Cloud Run job joined
#     to YOUR network with Direct VPC egress for all traffic. It reaches what your VPC reaches (private Cloud SQL, private
#     addresses, on-premises over your VPN or Interconnect) and the internet ONLY if your VPC routes it there (your Cloud
#     NAT). Its own account hubbaro-run-internal, its own bucket, its own secrets (integrate-int-*). Your subnet needs
#     Private Google Access so it can reach Cloud Storage and Secret Manager without the internet: this turns it on.
#   RUN_EXTERNAL=yes: the EXTERNAL runner, a separate Cloud Run job with NO network attachment - it reaches public
#     addresses only (partner SFTP, SaaS APIs) and can never reach your VPC. Its own account hubbaro-run-external, its
#     own bucket, its own secrets (integrate-ext-*).
# Nothing is shared between them: separate jobs, accounts, buckets and secret names, so one can never read the other's
# files or secrets. A pipeline that reads outside and writes inside runs as two runs that hand over through a bucket or
# subscription you pick. Data access for the internal runner (one bucket, subscription, topic or Cloud SQL instance) is
# given later, per resource you pick in Hubbaro, through a plan someone else approves, with an end time - never here.
#   RUN_TRIGGERS=yes (with either runner): files arriving in a bucket you pick can start a pipeline. Eventarc sends the
#     event to the agent (never to a run directly), the agent tells Hubbaro the bucket and file name only, and Hubbaro
#     starts the pipeline's approved version. Creates hubbaro-events, which may only call the agent; the agent makes
#     each bucket's trigger only after a person approves it in Hubbaro.
HOST_NUMBER="${HOST_NUMBER:-$(gcloud projects describe "${HOST}" --format='value(projectNumber)')}"
# THE AGENT'S SETTINGS ARE ONE "|"-SEPARATED LIST (15 Dec 2026, OPS-4): it was "@"-separated ("^@^"), and every
# service-account address carries an "@", so gcloud run deploy refused it ("Bad syntax for dict arg") and no client's
# Google connection could ever start its agent. No setting value carries a "|".
RUNNER_ENV=""
runner() {  # runner <kind: internal|external> <prefix: int|ext>
  local KIND="$1" PFX="$2" SA_NAME="hubbaro-run-$1" JOB="hubbaro-run-$1" BKT="hubbaro-runs-$2-${HOST}"
  local SA="${SA_NAME}@${HOST}.iam.gserviceaccount.com" NET_ARGS=() COND
  gcloud iam service-accounts create "${SA_NAME}" --project "${HOST}" \
    --display-name "Hubbaro ${KIND} runner (its own bucket and integrate-${PFX}-* secrets only)" >/dev/null 2>&1 \
    || say "  ${SA_NAME} already exists - reusing it"
  if ! gcloud storage buckets describe "gs://${BKT}" --project "${HOST}" >/dev/null 2>&1; then
    gcloud storage buckets create "gs://${BKT}" --project "${HOST}" --location "${REGION}" \
      --uniform-bucket-level-access --public-access-prevention >/dev/null
  fi
  printf '%s' '{"rule": [{"action": {"type": "Delete"}, "condition": {"age": 30}}]}' > "${COND_FILE}.lc"
  gcloud storage buckets update "gs://${BKT}" --lifecycle-file "${COND_FILE}.lc" >/dev/null
  rm -f "${COND_FILE}.lc"
  for M in "${AGENT_SA}" "${SA}"; do
    for R in roles/storage.objectViewer roles/storage.objectCreator; do
      gcloud storage buckets add-iam-policy-binding "gs://${BKT}" --member "serviceAccount:${M}" --role "${R}" >/dev/null
    done
  done
  if [ "${KIND}" = "internal" ]; then
    NET_ARGS=(--network "${RUN_NETWORK}" --subnet "${RUN_SUBNET}" --vpc-egress all-traffic)
  fi
  gcloud run jobs deploy "${JOB}" --project "${HOST}" --region "${REGION}" --image "${AGENT_IMAGE}" \
    --service-account "${SA}" --command python3 --args=-m,relay.integration_job \
    --max-retries 0 --task-timeout 86400s --tasks 1 --cpu 1 --memory 2Gi "${NET_ARGS[@]}" \
    --labels "managed-by=hubbaro,hubbaro-purpose=integration-runs,hubbaro-runner=${KIND}" --quiet >/dev/null
  gcloud run jobs add-iam-policy-binding "${JOB}" --project "${HOST}" --region "${REGION}" \
    --member "serviceAccount:${AGENT_SA}" --role roles/run.developer --quiet >/dev/null
  gcloud iam service-accounts add-iam-policy-binding "${SA}" --project "${HOST}" \
    --member "serviceAccount:${AGENT_SA}" --role roles/iam.serviceAccountUser --condition=None --quiet >/dev/null
  COND="{\"title\": \"hubbaro-integrate-${PFX}-secrets-only\", \"description\": \"Hubbaro ${KIND} runner: secrets named integrate-${PFX}-* only\", \"expression\": \"resource.name.startsWith('projects/${HOST_NUMBER}/secrets/integrate-${PFX}-')\"}"
  printf '%s' "${COND}" > "${COND_FILE}.sec"
  gcloud projects add-iam-policy-binding "${HOST}" --member "serviceAccount:${SA}" \
    --role roles/secretmanager.secretAccessor --condition-from-file "${COND_FILE}.sec" --quiet >/dev/null
  rm -f "${COND_FILE}.sec"
  local UP; UP="$(printf '%s' "${KIND}" | tr '[:lower:]' '[:upper:]')"
  # The runner contract's settings (relay/cloud_runners.py): <setting>_<KIND>, names only.
  RUNNER_ENV="${RUNNER_ENV}|HUBBARO_RUN_JOB_${UP}=projects/${HOST}/locations/${REGION}/jobs/${JOB}|HUBBARO_RUNS_BUCKET_${UP}=${BKT}|HUBBARO_RUN_IDENTITY_${UP}=${SA_NAME}|HUBBARO_RUN_ENVIRONMENT_${UP}=Cloud Run ${REGION}"
  say "  ${KIND} runner: job ${JOB} as ${SA}; files in gs://${BKT}; secrets integrate-${PFX}-* only"
}
if [ "${RUN_INTERNAL:-no}" = "yes" ] || [ "${RUN_EXTERNAL:-no}" = "yes" ]; then
  step "Isolated runners (integration pipelines)"
fi
if [ "${RUN_INTERNAL:-no}" = "yes" ]; then
  [ -n "${RUN_NETWORK:-}" ] && [ -n "${RUN_SUBNET:-}" ] \
    || { say "RUN_INTERNAL=yes needs RUN_NETWORK (your VPC) and RUN_SUBNET (a subnet of it in ${REGION})."; exit 1; }
  PGA="$(gcloud compute networks subnets describe "${RUN_SUBNET}" --project "${HOST}" --region "${REGION}" \
    --format='value(privateIpGoogleAccess,network)' 2>/dev/null || true)"
  [ -n "${PGA}" ] || { say "Subnet ${RUN_SUBNET} was not found in ${HOST} (${REGION}). Name a subnet of ${RUN_NETWORK} in ${REGION}."; exit 1; }
  case "${PGA}" in
    *"/networks/${RUN_NETWORK}") ;;
    *) say "Subnet ${RUN_SUBNET} is not in network ${RUN_NETWORK}."; exit 1 ;;
  esac
  if [ "${PGA%%[[:space:]]*}" != "True" ]; then
    gcloud compute networks subnets update "${RUN_SUBNET}" --project "${HOST}" --region "${REGION}" \
      --enable-private-ip-google-access --quiet >/dev/null
    say "  turned on Private Google Access on ${RUN_SUBNET} (needed to reach Cloud Storage and Secret Manager privately)"
  fi
  runner internal int
  RUNNER_ENV="${RUNNER_ENV}|HUBBARO_RUN_NETWORK_INTERNAL=${RUN_NETWORK}|HUBBARO_RUN_SUBNET_INTERNAL=${RUN_SUBNET}|HUBBARO_RUN_PRINCIPAL_INTERNAL=hubbaro-run-internal@${HOST}.iam.gserviceaccount.com"
  # A DATABASE LOGIN FOR THE INTERNAL RUNNER (Cloud SQL IAM sign-in): the agent may make and remove Cloud SQL users -
  # only for hubbaro-run-internal, which Hubbaro checks; what a user may do inside a database is your own GRANT.
  # Pub/Sub cannot take a condition on a project role, so a subscription's or topic's role is set on that one
  # subscription or topic itself: the agent may read and set Pub/Sub access policies (nothing else in Pub/Sub, and
  # nothing outside it); Hubbaro gives only Pub/Sub Subscriber or Publisher, to hubbaro-run-internal only.
  SQL_ROLE_ID="hubbaroRunSqlUsers"
  SQL_PERMISSIONS="cloudsql.instances.get,cloudsql.users.create,cloudsql.users.delete,cloudsql.users.list,pubsub.subscriptions.get,pubsub.subscriptions.getIamPolicy,pubsub.subscriptions.setIamPolicy,pubsub.topics.get,pubsub.topics.getIamPolicy,pubsub.topics.setIamPolicy"
  if gcloud iam roles describe "${SQL_ROLE_ID}" --project "${HOST}" >/dev/null 2>&1; then
    gcloud iam roles update "${SQL_ROLE_ID}" --project "${HOST}" --quiet --permissions "${SQL_PERMISSIONS}" >/dev/null
  else
    gcloud iam roles create "${SQL_ROLE_ID}" --project "${HOST}" --title "Hubbaro internal runner data access" --stage GA \
      --description "Lets the Hubbaro agent give the internal runner a Cloud SQL login or one Pub/Sub subscription or topic you picked." \
      --permissions "${SQL_PERMISSIONS}" >/dev/null
  fi
  gcloud projects add-iam-policy-binding "${HOST}" --member "serviceAccount:${AGENT_SA}" \
    --role "projects/${HOST}/roles/${SQL_ROLE_ID}" --condition=None --quiet >/dev/null
  say "  data roles for the internal runner: given per approved plan, one resource each, with an end time"
fi
if [ "${RUN_EXTERNAL:-no}" = "yes" ]; then
  runner external ext
fi
# AIRLOCK WRITER KEYS (3 Dec 2026, relay/airlock.py): with a runner on, one Secret Manager secret per runner side,
# made here with a fixed name, so the agent's airlock signing key outlives a restart. The agent may add, read and
# destroy versions of THESE secrets only (granted on each secret, not the project); no runner and no other account
# can read them. One active version at a time (Secret Manager bills per active version; the first six are free).
if [ "${RUN_INTERNAL:-no}" = "yes" ] || [ "${RUN_EXTERNAL:-no}" = "yes" ]; then
  gcloud services enable secretmanager.googleapis.com --project "${HOST}" >/dev/null 2>&1 || true
  for K in internal external; do
    case "${K}" in internal) ON="${RUN_INTERNAL:-no}" ;; *) ON="${RUN_EXTERNAL:-no}" ;; esac
    [ "${ON}" = "yes" ] || continue
    AIRLOCK_KEY_NAME="hubbaro-airlock-writer-${K}"
    gcloud secrets create "${AIRLOCK_KEY_NAME}" --project "${HOST}" --replication-policy automatic \
      --labels "managed-by=hubbaro,hubbaro-purpose=airlock-writer-key" >/dev/null 2>&1 \
      || say "  ${AIRLOCK_KEY_NAME} already exists - reusing it"
    for R in roles/secretmanager.secretVersionManager roles/secretmanager.secretAccessor; do
      gcloud secrets add-iam-policy-binding "${AIRLOCK_KEY_NAME}" --project "${HOST}" \
        --member "serviceAccount:${AGENT_SA}" --role "${R}" --condition=None --quiet >/dev/null
    done
  done
  RUNNER_ENV="${RUNNER_ENV}|HUBBARO_AIRLOCK_KEY_STORE=secretmanager"
  say "  airlock signing keys: kept in hubbaro-airlock-writer-* secrets that only ${AGENT_SA} can use"
fi
if [ "${RUN_TRIGGERS:-no}" = "yes" ] && [ -n "${RUNNER_ENV}" ]; then
  step "Triggers (files arriving in a bucket you pick)"
  gcloud services enable eventarc.googleapis.com pubsub.googleapis.com --project "${HOST}" >/dev/null 2>&1 || true
  EVENTS_SA="hubbaro-events@${HOST}.iam.gserviceaccount.com"
  gcloud iam service-accounts create hubbaro-events --project "${HOST}" \
    --display-name "Hubbaro triggers (may only call the Hubbaro agent)" >/dev/null 2>&1 || say "  hubbaro-events already exists - reusing it"
  # Cloud Storage's own service agent publishes the events (Google's requirement for Cloud Storage triggers).
  GCS_AGENT="$(gcloud storage service-agent --project "${HOST}" 2>/dev/null || true)"
  [ -n "${GCS_AGENT}" ] && gcloud projects add-iam-policy-binding "${HOST}" --member "serviceAccount:${GCS_AGENT}" \
    --role roles/pubsub.publisher --condition=None --quiet >/dev/null
  gcloud projects add-iam-policy-binding "${HOST}" --member "serviceAccount:${EVENTS_SA}" \
    --role roles/eventarc.eventReceiver --condition=None --quiet >/dev/null
  # The agent may make and remove Eventarc triggers that run as hubbaro-events - which may only call the agent - for a
  # trigger a person approved in Hubbaro; it may act as hubbaro-events and no other account for that.
  TRIG_ROLE_ID="hubbaroRunTriggers"
  TRIG_PERMISSIONS="eventarc.triggers.create,eventarc.triggers.delete,eventarc.triggers.get,eventarc.triggers.list,eventarc.operations.get,storage.buckets.get,run.services.get"
  if gcloud iam roles describe "${TRIG_ROLE_ID}" --project "${HOST}" >/dev/null 2>&1; then
    gcloud iam roles update "${TRIG_ROLE_ID}" --project "${HOST}" --quiet --permissions "${TRIG_PERMISSIONS}" >/dev/null
  else
    gcloud iam roles create "${TRIG_ROLE_ID}" --project "${HOST}" --title "Hubbaro file triggers" --stage GA \
      --description "Lets the Hubbaro agent make the file triggers you approve; each one only calls the agent." \
      --permissions "${TRIG_PERMISSIONS}" >/dev/null
  fi
  gcloud projects add-iam-policy-binding "${HOST}" --member "serviceAccount:${AGENT_SA}" \
    --role "projects/${HOST}/roles/${TRIG_ROLE_ID}" --condition=None --quiet >/dev/null
  gcloud iam service-accounts add-iam-policy-binding "${EVENTS_SA}" --project "${HOST}" \
    --member "serviceAccount:${AGENT_SA}" --role roles/iam.serviceAccountUser --condition=None --quiet >/dev/null
  RUNNER_ENV="${RUNNER_ENV}|HUBBARO_RUN_TRIGGERS_ACCOUNT=${EVENTS_SA}"
  say "  hubbaro-events may call the agent only (given when the agent starts)"
fi

step "Starting the agent"
JOINED_ROLES="$(printf '%s' "${ROLES}" | tr ' ' ',')"
JOINED_PROJECTS="$(IFS=','; printf '%s' "${PROJECT_LIST[*]}")"
# 1 CPU AND 2 GiB, ONE COPY (30 Nov 2026): the agent runs Terraform, which needs the memory (Cloud Run's default of
# 512 MiB is too little); one copy, because a second would join Hubbaro as a second agent.
gcloud run deploy hubbaro-agent --project "${HOST}" --region "${REGION}" --image "${AGENT_IMAGE}" \
  --service-account "${AGENT_SA}" --no-allow-unauthenticated --min-instances=1 --no-cpu-throttling --quiet \
  --cpu 1 --memory 2Gi --max-instances 1 \
  --set-env-vars "^|^CLOUD_PROVIDER=gcp|GCP_PROJECT_ID=${HOST}|SAAS_API_BASE_URL=${HUBBARO_API}|RELAY_TENANT_ID=${HUBBARO_ORG}|ENABLE_EXECUTION=true|HUBBARO_JOIN_CODE=${HUBBARO_JOIN_CODE}|HUBBARO_GCP_ONE_CONNECTION=true|HUBBARO_AGENT_NAME=gcp-${HOST}|HUBBARO_GCP_HOST_PROJECT=${HOST}|HUBBARO_GCP_PROJECTS=${JOINED_PROJECTS}|HUBBARO_GCP_AGENT_ACCOUNT=${AGENT_SA}|HUBBARO_GCP_CHANGE_ACCOUNT=${CHANGE_SA}|HUBBARO_GCP_ROLES=${JOINED_ROLES}|HUBBARO_GCP_STATE_BUCKET=${BUCKET}|HUBBARO_GCP_BILLING_ACCOUNT=${BILLING}|HUBBARO_GCP_BILLING_READ=${BILLING_READ}|HUBBARO_GCP_REGION=${REGION}|HUBBARO_RUN_JOB=projects/${HOST}/locations/${REGION}/jobs/${RUN_JOB}|HUBBARO_RUNS_BUCKET=${RUNS_BUCKET}|HUBBARO_GCP_SERVER_SCRIPTS=${SERVER_SCRIPTS_ON}|HUBBARO_RUN_SECRETS=${RUN_SECRETS_KIND}${RUNNER_ENV}" \
  >/dev/null
if [ -n "${EVENTS_SA:-}" ]; then
  gcloud run services add-iam-policy-binding hubbaro-agent --project "${HOST}" --region "${REGION}" \
    --member "serviceAccount:${EVENTS_SA}" --role roles/run.invoker --quiet >/dev/null
  say "  hubbaro-events may call the agent (and nothing else) to say a file arrived"
fi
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
  if [ "${SERVER_SCRIPTS_ON}" = "true" ]; then say "  gcloud iam roles delete ${SCRIPTS_ROLE_ID} --project ${P}"; fi
done
if [ -n "${RUN_SECRETS_KIND}" ]; then
  say "  gcloud projects remove-iam-policy-binding ${HOST} --member serviceAccount:${RUN_SA} --role roles/secretmanager.secretAccessor --all"
fi
say "  gcloud iam service-accounts delete ${RUN_SA} --project ${HOST}"
for K in internal external; do
  case "${RUNNER_ENV}" in
    *"jobs/hubbaro-run-${K}"*)
      say "  gcloud run jobs delete hubbaro-run-${K} --project ${HOST} --region ${REGION}"
      say "  gcloud storage rm -r gs://hubbaro-runs-${K:0:3}-${HOST}"
      say "  gcloud projects remove-iam-policy-binding ${HOST} --member serviceAccount:hubbaro-run-${K}@${HOST}.iam.gserviceaccount.com --role roles/secretmanager.secretAccessor --all"
      say "  gcloud iam service-accounts delete hubbaro-run-${K}@${HOST}.iam.gserviceaccount.com --project ${HOST}" ;;
  esac
done
if [ -n "${EVENTS_SA:-}" ]; then
  say "  gcloud eventarc triggers list --project ${HOST} --filter labels.managed-by=hubbaro   (delete each one listed)"
  say "  gcloud iam service-accounts delete ${EVENTS_SA} --project ${HOST}"
fi
case "${RUNNER_ENV}" in *HUBBARO_AIRLOCK_KEY_STORE*)
  for K in internal external; do
    say "  gcloud secrets delete hubbaro-airlock-writer-${K} --project ${HOST}   (if it was made)"
  done ;; esac
case "${RUNNER_ENV}" in *HUBBARO_RUN_PRINCIPAL_INTERNAL*)
  say "  gcloud iam roles delete hubbaroRunSqlUsers --project ${HOST}" ;; esac
if [ -n "${EVENTS_SA:-}" ]; then
  say "  gcloud iam roles delete hubbaroRunTriggers --project ${HOST}"
fi
say "  gcloud iam service-accounts delete ${CHANGE_SA} --project ${HOST}"
say "  gcloud iam service-accounts delete ${AGENT_SA} --project ${HOST}"

# LumiTure Cloud Onboarding

> 繁體中文（IT SOP）：[`README.zh-TW.md`](README.zh-TW.md)

> Guided, low-install, customer-driven onboarding flows that grant [LumiTure](https://app.lumiture.ai) **read-only** access to a customer's cloud **billing/cost data** (AWS adds narrowly scoped billing-export management — see [`aws/README.md`](aws/README.md#what-lumiture-can-and-cannot-do)) — each on that cloud's own native surface, in the customer's own identity. LumiTure never sees the customer's credentials.

This repo holds **one sibling flow per cloud**. They share a consistent shape (a guided entry point + the same "form values" contract the in-product wizard expects) but each runs on its cloud's native surface — we deliberately do **not** couple three credential ceremonies into one apply. See the [decision record](#design-decision).

## Clouds

| Cloud | Folder | Native surface | Customer grant | IaC | Status |
|---|---|---|---|---|---|
| **GCP** | [`gcp/`](gcp/) | Google Cloud Shell ([badge](gcp/README.md#try-it)) | IAM on existing BQ export | Terraform | ✅ Live |
| **Azure** | [`azure/`](azure/) | Azure Cloud Shell + browser admin-consent | Admin-consent + Cost Management Reader + Storage Blob Data Reader | Bicep | ✅ Live |
| **AWS** | [`aws/`](aws/) | AWS CloudShell / CloudFormation | Cross-account IAM role (+ ExternalId); export-management writes limited to two dedicated buckets | CloudFormation | ✅ Live |

**Cannot grant access?** Use the [file-upload fallback](file-upload/README.md): you export the billing files yourself and send them to LumiTure.

Start with the per-cloud README:
- **[`gcp/README.md`](gcp/README.md)** — "Open in Cloud Shell" badge → guided grant
- **[`azure/README.md`](azure/README.md)** — open Azure Cloud Shell → clone → guided grant
- **[`aws/README.md`](aws/README.md)** — open AWS CloudShell → clone → cross-account role (LumiTure provisions the exports itself)

## Why per-cloud, not one unified apply

Each cloud's grant is structurally different (GCP IAM on a BQ dataset; Azure admin-consent + RBAC + a cost export; AWS a cross-account role), runs on a different native surface, and lands data through a different path. Forcing them into a single Terraform apply or one Cloud Shell run would couple three independent credential ceremonies and forfeit the zero-credential property each native shell provides.

**What is shared** is the *packaging and contract*, not the execution: a consistent variable/output shape per cloud, and a parallel same-shaped onboarding flow.

## Releasing the preflight scripts

Customers run `gcp/preflight.sh` and `azure/preflight.sh` under a highly privileged identity, so the READMEs pin each download to a reviewed commit plus its sha256 (current: `gcp/` at tag `preflight-v1`, `azure/` at tag `preflight-v2`). `main` is protected: changes land only through a reviewed PR. After merging a change to either script:

1. Tag the merge commit: `git tag -a preflight-vN <sha> && git push origin preflight-vN`.
2. Recompute each script's hash from that commit: `git show <sha>:gcp/preflight.sh | sha256sum` (same for `azure/`).
3. Update the commit SHA and hash in the four per-cloud READMEs (EN + 繁中), and in any customer-facing letters or runbooks that quote them.

## License

MIT — see [`LICENSE`](LICENSE).

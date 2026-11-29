# Azure setup

How the demo database was created. Every command names the subscription explicitly, so nothing lands in a default subscription by accident. Replace the bracketed values.

```bash
az login
az group create -n rg-four-systems-demo -l centralus --subscription "<subscription>"

# Server: Microsoft Entra sign-in only, so no SQL password exists
az sql server create -n <server-name> -g rg-four-systems-demo -l centralus --subscription "<subscription>" \
  --enable-ad-only-auth --external-admin-principal-type User \
  --external-admin-name <you@yourdomain> --external-admin-sid <your-entra-object-id> \
  --minimal-tls-version 1.2

# Database: serverless, free offer, pauses (never bills) when the monthly free allowance is used
az sql db create -n fsoa -s <server-name> -g rg-four-systems-demo --subscription "<subscription>" \
  -e GeneralPurpose -f Gen5 -c 2 --compute-model Serverless \
  --use-free-limit --free-limit-exhaustion-behavior AutoPause --backup-storage-redundancy Local

# Firewall: your current IP address only
az sql server firewall-rule create -s <server-name> -g rg-four-systems-demo --subscription "<subscription>" \
  -n build-machine --start-ip-address <your-ip> --end-ip-address <your-ip>
```

Notes from the build:

- A subscription that has never held a SQL server needs the provider registered once: `az provider register --namespace Microsoft.Sql --subscription "<subscription>" --wait`.
- If a region is not accepting new SQL servers, pick another; the free offer is available in most regions.
- To verify the free offer is on: `az sql db show ... --query "{free:useFreeLimit, whenUsedUp:freeLimitExhaustionBehavior}"` should show `true` and `AutoPause`.
- When your IP address changes, update the firewall rule rather than opening a range.
- To remove everything: `az group delete -n rg-four-systems-demo --subscription "<subscription>"`.

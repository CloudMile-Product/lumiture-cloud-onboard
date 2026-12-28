#!/usr/bin/env bash
# Checks an ea-push deployment. Read-only: it changes nothing and prints no secrets.
#   before   settings, permissions and network setup. Run in Azure Cloud Shell before you deploy.
#   network  connections. Run on a machine in the VNet (needs only bash and curl), ideally in the Function's subnet range.
#   after    a deployed Function: code, secret, network, events. Run in Azure Cloud Shell.
set -uo pipefail
usage() { cat <<'U'
check.sh before  -g GROUP -n FUNCTION -s EXPORT_STORAGE [-c CONTAINER] [-l REGION] [-v KEY_VAULT -k SECRET_NAME]
                 [-f FUNCTION_SUBNET_ID] [-p PRIVATE_ENDPOINT_SUBNET_ID] [-z DNS_ZONE_ID]
check.sh network -s EXPORT_STORAGE -t LUMITURE_STORAGE [-v KEY_VAULT] [-P]     -P: export storage must resolve to a private IP
check.sh after   -g GROUP -n FUNCTION
U
exit 2; }
BAD=0
ok() { echo "[ OK ] $*"; }; warn() { echo "[WARN] $*"; }; bad() { echo "[FAIL] $*"; BAD=$((BAD+1)); }
MODE=${1:-}; [ $# -gt 0 ] && shift
G='' N='' S='' C='' L='' V='' K='lumiture-ea-push' F='' PE='' Z='' T='' PRIV=''
while getopts g:n:s:c:l:v:k:f:p:z:t:P o; do case $o in
  g) G=$OPTARG;; n) N=$OPTARG;; s) S=$OPTARG;; c) C=$OPTARG;; l) L=$OPTARG;; v) V=$OPTARG;; k) K=$OPTARG;;
  f) F=$OPTARG;; p) PE=$OPTARG;; z) Z=$OPTARG;; t) T=$OPTARG;; P) PRIV=1;; *) usage;; esac; done
ARM=https://management.azure.com
get() { az rest --method get --url "$ARM$1" -o json 2>/dev/null; }
lower() { tr '[:upper:]' '[:lower:]'; }

can() { # scope action label: do your roles on this scope include the action?
  local r; r=$(get "$1/providers/Microsoft.Authorization/permissions?api-version=2022-04-01" | jq -r --arg a "$2" '
    def m($p): ($a|ascii_downcase) | test("^" + ($p|ascii_downcase|gsub("\\.";"\\.")|gsub("\\*";".*")) + "$");
    [.value[] | select(any(.actions[]; m(.)) and (any(.notActions[]; m(.))|not))] | length > 0')
  case $r in true) ok "$3";; false) bad "$3: your roles do not allow $2";; *) warn "$3: could not read your permissions";; esac; }

subnet() { # id label delegated
  local j vnet; j=$(get "$1?api-version=2023-11-01"); [ -n "$j" ] || { bad "$2 not found, or you cannot read it: $1"; return; }
  can "$1" Microsoft.Network/virtualNetworks/subnets/join/action "$2: right to join it"
  if [ "$3" = yes ]; then
    [ "$(jq -r '[.properties.delegations[]?.properties.serviceName]|join(",")' <<<"$j")" = Microsoft.App/environments ] \
      && ok "$2 is delegated to Microsoft.App/environments" || bad "$2 must be delegated to Microsoft.App/environments"
    local size; size=$(jq -r '.properties.addressPrefix // .properties.addressPrefixes[0]' <<<"$j"); size=${size#*/}
    [ "$size" -le 27 ] && ok "$2 is /$size" || bad "$2 is /$size: it must be /27 or larger"
  else
    [ "$(jq '.properties.delegations|length' <<<"$j")" = 0 ] && ok "$2 is not delegated" || bad "$2 is delegated: private endpoints cannot use it"
  fi
  local nsg; nsg=$(jq -r '.properties.networkSecurityGroup.id // empty' <<<"$j")
  if [ "$3" = yes ] && [ -n "$nsg" ]; then
    local d; d=$(get "$nsg?api-version=2023-11-01" | jq -r '[.properties.securityRules[]|select(.properties.direction=="Outbound" and .properties.access=="Deny")|.name]|join(", ")')
    [ -z "$d" ] || warn "$2 has outbound deny rules ($d): allow the destinations in the README first, or the code installation hangs"
  fi
  [ "$3" = yes ] && [ "$(jq -r '.properties.routeTable.id // empty' <<<"$j")" ] && warn "$2 has a route table: if it sends traffic to a firewall, allow the README's destinations there"
  vnet=$(get "${1%/subnets/*}?api-version=2023-11-01")
  [ "$3" = yes ] || return 0
  [ "$(jq -r .location <<<"$vnet")" = "$L" ] && ok "the VNet is in $L" || bad "the VNet is in $(jq -r .location <<<"$vnet"), the Function in $L: they must match"
  local dns; dns=$(jq -r '(.properties.dhcpOptions.dnsServers // [])|join(", ")' <<<"$vnet")
  [ -z "$dns" ] && ok "the VNet uses Azure-provided DNS" || warn "the VNet uses its own DNS servers ($dns): use the DNS zone they resolve from, do not create one"
}

before() {
  [ -n "$G" ] && [ -n "$N" ] && [ -n "$S" ] || usage
  local sub rg p st; sub=$(az account show --query id -o tsv 2>/dev/null) || { bad "not signed in: run az login"; return; }
  echo "Subscription $sub"
  rg=$(get "/subscriptions/$sub/resourceGroups/$G?api-version=2021-04-01"); [ -n "$rg" ] || { bad "resource group $G not found in this subscription, or you cannot read it"; return; }
  L=${L:-$(jq -r .location <<<"$rg")}; L=$(echo "$L" | tr -d ' ' | lower)
  for p in Web Storage EventGrid ManagedIdentity Insights OperationalInsights ${F:+App Network}; do
    st=$(az provider show -n "Microsoft.$p" --query registrationState -o tsv 2>/dev/null)
    case $st in Registered) ok "Microsoft.$p is registered";; '') warn "could not read whether Microsoft.$p is registered";; *) bad "Microsoft.$p is not registered: az provider register -n Microsoft.$p";; esac; done
  if [ -n "$(get "/subscriptions/$sub/resourceGroups/$G/providers/Microsoft.Web/sites/$N?api-version=2023-12-01")" ]; then ok "$N exists in $G: deploying updates it"
  else case $(az rest --method post --url "$ARM/subscriptions/$sub/providers/Microsoft.Web/checknameavailability?api-version=2023-12-01" --body "{\"name\":\"$N\",\"type\":\"Microsoft.Web/sites\"}" --query nameAvailable -o tsv 2>/dev/null | lower) in
    true) ok "the name $N is free";; false) bad "the name $N is taken: choose another";; *) warn "could not check the name $N";; esac; fi
  can "/subscriptions/$sub/resourceGroups/$G" Microsoft.Web/sites/write "right to create the Function in $G"
  can "/subscriptions/$sub/resourceGroups/$G" Microsoft.Authorization/roleAssignments/write "right to assign roles in $G"

  local a id top tops; a=$(az storage account show -n "$S" -o json 2>/dev/null)
  if [ -z "$a" ]; then bad "storage account $S not found in this subscription, or you cannot read it"; else
    id=$(jq -r .id <<<"$a"); ok "storage account $S found in $(jq -r .resourceGroup <<<"$a")"
    can "$id" Microsoft.Authorization/roleAssignments/write "right to assign roles on $S"
    [ -z "$C" ] || { [ -n "$(get "$id/blobServices/default/containers/$C?api-version=2023-05-01")" ] && ok "container $C exists" || bad "container $C not found in $S, or you cannot read it"; }
    if [ "$(jq -r '.publicNetworkAccess // "Enabled"' <<<"$a")" = Disabled ] || [ "$(jq -r .networkRuleSet.defaultAction <<<"$a")" = Deny ]; then
      if [ -n "$PE" ]; then ok "$S restricts public access, and you chose private endpoints"
      elif [ -n "$F" ]; then warn "$S restricts public access: without -p the Function can read it only if your network already has a private route to it"
      else bad "$S restricts public access: choose VNet + private endpoints (-f and -p)"; fi
      jq -r '.networkRuleSet.bypass // ""' <<<"$a" | grep -q AzureServices || bad "$S does not allow trusted Microsoft services: exports cannot write to it"
      warn "make sure the export itself has a system-assigned identity with Storage Blob Data Contributor on $S"
    fi
    if [ "$(jq '[.privateEndpointConnections[]?|select(.privateLinkServiceConnectionState.status=="Approved")]|length' <<<"$a")" -gt 0 ]; then
      warn "$S already has private endpoints: do not create another in the form unless your network team agrees"
    elif [ -n "$PE" ]; then warn "$S has no private endpoint: choose \"create one\" in the form"; fi
    tops=$(get "${id%/providers/*}/providers/Microsoft.EventGrid/systemTopics?api-version=2022-06-15"); top=$(jq -r --arg s "$id" '.value[]|select((.properties.source|ascii_downcase)==($s|ascii_downcase))|.name' <<<"$tops")
    if [ -z "$tops" ]; then warn "could not list Event Grid system topics. Look under Events on $S: if it has one, enter its name in the form"
    elif [ -z "$top" ]; then ok "$S has no Event Grid system topic: leave the field empty"
    elif [ "$top" = "$S-topic" ]; then ok "$S has the topic $top: leave the field empty"
    else warn "$S already has a system topic. Enter this name in the form: $top"; fi
  fi

  if [ -n "$V" ]; then local v vid; v=$(az keyvault show -n "$V" -o json 2>/dev/null)
    if [ -z "$v" ]; then bad "Key Vault $V not found in this subscription, or you cannot read it"; else vid=$(jq -r .id <<<"$v")
      [ "$(jq -r .properties.enableRbacAuthorization <<<"$v")" = true ] && ok "$V uses Azure RBAC" || bad "$V uses access policies: it must use Azure RBAC"
      [ -n "$(get "$vid/secrets/$K?api-version=2023-07-01")" ] && ok "secret $K exists" || bad "secret $K not found in $V, or you cannot read its properties"
      can "$vid" Microsoft.Authorization/roleAssignments/write "right to assign roles on $V"
      if [ "$(jq -r '.properties.publicNetworkAccess // "Enabled"' <<<"$v")" = Disabled ] || [ "$(jq -r '.properties.networkAcls.defaultAction // "Allow"' <<<"$v")" = Deny ]; then
        warn "$V has its firewall on: the Function must reach it through the VNet"; fi; fi; fi

  [ -z "$F$PE" ] && [ -z "$Z" ] || [ -n "$F" ] || bad "a VNet setup needs the Function subnet (-f)"
  [ -z "$F" ] || subnet "$F" "Function subnet" yes
  if [ -n "$PE" ]; then
    [ "$(echo "$F" | lower)" != "$(echo "$PE" | lower)" ] || bad "the two subnets must be different"
    subnet "$PE" "private endpoint subnet" no
    if [ -n "$Z" ]; then
      if [ -n "$(get "$Z?api-version=2020-06-01")" ]; then ok "DNS zone found"; can "$Z" Microsoft.Network/privateDnsZones/join/action "right to use the DNS zone"
        get "$Z/virtualNetworkLinks?api-version=2020-06-01" | jq -e --arg v "${PE%/subnets/*}" 'any(.value[]; (.properties.virtualNetwork.id|ascii_downcase)==($v|ascii_downcase))' >/dev/null \
          && ok "the zone is linked to this VNet" || warn "the zone is not linked to this VNet: correct only if your own DNS servers use it through another VNet"
      else bad "DNS zone not found, or you cannot read it: $Z"; fi
    else warn "no DNS zone given (-z): the form will have to create one. Ask your network team first"; fi; fi
  echo "This cannot see firewalls or test connections. For those, run: check.sh network"
}

reach() { # host label private?
  local out rc ip code; out=$(curl -s -o /dev/null -m 10 -w '%{remote_ip} %{http_code}' "https://$1/" 2>/dev/null); rc=$?; ip=${out% *}; code=${out##* }
  case $rc in
    0) if [ -n "$3" ] && ! [[ $ip =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]]; then bad "$2: $1 resolves to the public address $ip. Check the private endpoint and the DNS zone"
       else ok "$2: $1 ($ip, HTTP $code)"; fi;;
    6) bad "$2: $1 does not resolve. Check DNS";;
    7) bad "$2: $1 refused the connection or is blocked by a firewall";;
    28) bad "$2: $1 timed out. A firewall is probably dropping it";;
    35|60) bad "$2: $1 answered, but its TLS certificate is not trusted. Is a proxy inspecting HTTPS?";;
    *) bad "$2: $1 failed (curl error $rc)";; esac; }
network() {
  [ -n "$S" ] && [ -n "$T" ] || usage
  [ -z "${HTTPS_PROXY:-}${https_proxy:-}" ] || warn "this machine uses a proxy. The Function does not, so unset it and run again"
  reach "$S.blob.core.windows.net" "export storage" "$PRIV"
  reach "$T.blob.core.windows.net" "LumiTure storage" ''
  reach login.microsoftonline.com "sign-in" ''
  [ -z "$V" ] || reach "$V.vault.azure.net" "Key Vault" ''
  reach github.com "code package" ''; reach release-assets.githubusercontent.com "code package download" ''
  reach management.azure.com "Azure, needed while deploying" ''
  echo "Any HTTP number means the connection works: 400 and 403 are normal here."
  echo "This tests from this machine. The Function's subnet can have different rules."
}

after() {
  [ -n "$G" ] && [ -n "$N" ] || usage
  local sub id s app fn code src topic; sub=$(az account show --query id -o tsv 2>/dev/null) || { bad "not signed in: run az login"; return; }
  id=/subscriptions/$sub/resourceGroups/$G/providers/Microsoft.Web/sites/$N; s=$(get "$id?api-version=2023-12-01")
  [ -n "$s" ] || { bad "Function App $N not found in $G, or you cannot read it"; return; }
  [ "$(jq -r .properties.state <<<"$s")" = Running ] && ok "$N is running" || bad "$N is $(jq -r .properties.state <<<"$s"): start it"
  code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' "https://$N.scm.azurewebsites.net/" 2>/dev/null)
  case $code in 000) bad "the installation service does not answer. In a VNet this usually means outbound traffic is blocked: allow the README's destinations, then deploy again";; *) ok "the installation service answers";; esac
  local dep; dep=$(get "$id/deployments?api-version=2023-12-01" | jq -r '(.value|sort_by(.properties.received_time)|last|.properties)|select(.)|"\(.status) \(.received_time)"' 2>/dev/null | head -1)
  case $dep in
    4*) ok "the last code installation succeeded (${dep#* })";;
    3*|-1*) bad "the last code installation failed (${dep#* }): check outbound access, then deploy again";;
    '') warn "could not read the status of the last code installation";;
    *) bad "the last code installation has not finished (started ${dep#* }). If that is more than a few minutes ago, outbound traffic is blocked";; esac
  fn=$(get "$id/functions?api-version=2023-12-01"); [ -z "$fn" ] || fn="read $(jq -r '[.value[]?.properties.name]|join(",")' <<<"$fn")"
  case $fn in '') warn "could not list the Function's code";; *on_export_blob*) ok "the code is installed";; *) bad "the code is not installed: deploy again and check the -onedeploy step";; esac
  app=$(az rest --method post --url "$ARM$id/config/appsettings/list?api-version=2023-12-01" --query "properties.{src:SOURCE_ACCOUNT,container:SOURCE_CONTAINER}" -o json 2>/dev/null)
  local kv; kv=$(get "$id/config/configreferences/appsettings?api-version=2022-03-01" | jq -r '(.value // .properties.keyToReferenceStatuses // [])|[.[]?|(.properties // .)|select(.status!=null)|.status]|unique|join(",")')
  case $kv in Resolved) ok "the Key Vault secret can be read";; '') warn "no Key Vault reference found: correct only if you typed the secret in the form";; *) bad "the Key Vault secret cannot be read ($kv): check that the vault uses Azure RBAC, the secret exists, and the Function can reach the vault";; esac
  [ "$(jq -r '.properties.virtualNetworkSubnetId // empty' <<<"$s")" ] && ok "connected to the VNet" || ok "not connected to a VNet"
  local n st; while IFS=$'\t' read -r n st; do [ -z "$n" ] || { [ "$st" = Approved ] && ok "private endpoint $n is approved" || bad "private endpoint $n is $st: ask the storage owner to approve it"; }; done < <(
    get "/subscriptions/$sub/resourceGroups/$G/providers/Microsoft.Network/privateEndpoints?api-version=2023-11-01" | jq -r --arg n "$N" '.value[]|select(.name==$n+"-host-blob" or .name==$n+"-export-blob")|[.name,.properties.privateLinkServiceConnections[0].properties.privateLinkServiceConnectionState.status]|@tsv')
  src=$(jq -r '.src // empty' <<<"$app"); src=$(az storage account show -n "${src:-none}" --query id -o tsv 2>/dev/null)
  [ -n "$src" ] || { bad "cannot find the export storage account from the settings, or you cannot read it"; return; }
  local tops sub_ want; tops=$(get "${src%/providers/*}/providers/Microsoft.EventGrid/systemTopics?api-version=2022-06-15"); topic=$(jq -r --arg s "$src" '.value[]|select((.properties.source|ascii_downcase)==($s|ascii_downcase))|.id' <<<"$tops")
  if [ -z "$tops" ]; then warn "could not list Event Grid system topics"
  elif [ -z "$topic" ]; then bad "the export storage account has no Event Grid system topic: deploy again"
  else
    sub_=$(get "$topic/eventSubscriptions/lumiture-ea-push-$N?api-version=2022-06-15"); st=$(jq -r '.properties.provisioningState // empty' <<<"$sub_")
    if [ "$st" != Succeeded ]; then bad "the event subscription lumiture-ea-push-$N is ${st:-missing, or you cannot read it}: deploy again"
    elif [ "$(jq -r '.properties.destination.properties.resourceId // ""' <<<"$sub_" | lower)" != "$(echo "$id/functions/on_export_blob" | lower)" ]; then bad "the event subscription does not point to this Function: deploy again"
    else want="/blobServices/default/containers/$(jq -r '.container // empty' <<<"$app")/blobs/"
      [ "$(jq -r '.properties.filter.subjectBeginsWith // ""' <<<"$sub_")" = "$want" ] && ok "the event subscription points to this Function and its container" || bad "the event subscription watches another container than SOURCE_CONTAINER: deploy again"; fi
    az monitor metrics list --resource "$topic" --metrics PublishSuccessCount DeliverySuccessCount DeliveryAttemptFailCount --offset 24h --interval 24h --aggregation Total -o json 2>/dev/null \
      | jq -r '[.value[]|{(.name.value):([.timeseries[].data[].total//0]|add//0)}]|add|"       last 24 h, all subscriptions of this storage account: \(.PublishSuccessCount) events, \(.DeliverySuccessCount) delivered, \(.DeliveryAttemptFailCount) failed attempts (retried)"'
  fi
  echo "Next: run the export, then look for \"Run summary\" in Application Insights (README, Verify)."
}

case $MODE in before|network|after) ;; *) usage;; esac
command -v curl >/dev/null || { echo "curl is required"; exit 2; }
[ "$MODE" = network ] || for x in az jq; do command -v $x >/dev/null || { echo "$x is required: use Azure Cloud Shell (Bash)"; exit 2; }; done
$MODE; echo; [ $BAD = 0 ] && echo "No failures." || { echo "$BAD to fix."; exit 1; }

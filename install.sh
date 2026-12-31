#!/bin/bash
set -e

# ============================================================
# FORTRESS IN A BOX - One-Click Installer
# Enterprise-grade security for NGOs, journalists & activists
# ============================================================

# colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Same namespaces the policies skip - not user workloads
PLATFORM_NS='^(kube-system|kube-public|kube-node-lease|argocd|monitoring|falco|kyverno|gke-managed-.*|gmp-system|gmp-public)$'

# Helm chart versions - these can change in each Fortress release
KYVERNO_CHART_VERSION=3.9.0
FALCO_CHART_VERSION=9.1.0
LOKI_CHART_VERSION=7.3.0
GRAFANA_CHART_VERSION=10.5.15
ARGOCD_CHART_VERSION=10.6.1

print_banner() {
    echo -e "${BLUE}"
    echo "╔════════════════════════════════════════════╗"
    echo "║         FORTRESS IN A BOX v2.2             ║"
    echo "║   Enterprise Security for Those Who Need   ║"
    echo "║              It Most :)                    ║"
    echo "╚════════════════════════════════════════════╝"
    echo -e "${NC}"
}

print_step() {
    echo -e "\n${YELLOW}[FORTRESS]${NC} $1"
}

print_success() {
    echo -e "${GREEN}[✓]${NC} $1"
}

print_error() {
    echo -e "${RED}[✗]${NC} $1"
    exit 1
}

# ============================================================
# PREFLIGHT CHECKS
# ============================================================
preflight_checks() {
    print_step "Running preflight checks..."

    command -v kubectl >/dev/null 2>&1 || print_error "kubectl not found. Please install kubectl first."
    command -v helm >/dev/null 2>&1 || print_error "helm not found. Please install helm first."

    kubectl cluster-info >/dev/null 2>&1 || print_error "Cannot connect to Kubernetes cluster. Check your kubeconfig."

    print_success "All preflight checks passed."
}

# ============================================================
# VERSION CHECK
# ============================================================
check_version() {
    FORTRESS_VERSION=$(awk '/targetRevision:/ {print $2; exit}' k8s/argocd/fortress-app.yaml 2>/dev/null || true)

    if [[ "$FORTRESS_VERSION" == "HEAD" ]]; then
        echo -e "${YELLOW}[!]${NC} You are installing the development version (main)."
        echo -e "    For a stable install, use a release: https://github.com/JoseLorenzana272/fortress-in-a-box/releases"
        # Enter or no input continues - only "n" stops
        read -r -p "    Continue with the development version? [Y/n] " CONTINUE_DEV || true
        if [[ "$CONTINUE_DEV" =~ ^[Nn] ]]; then
            echo -e "    Nothing was installed."
            exit 0
        fi
    elif [[ -n "$FORTRESS_VERSION" ]]; then
        print_success "Installing Fortress $FORTRESS_VERSION"
    fi
}

# ============================================================
# COLLECT USER INPUT
# ============================================================
collect_input() {
    print_step "Configuration..."

    echo -e "Enter your GitHub repository URL (e.g. https://github.com/org/repo):"
    read -r GITHUB_REPO

    echo -e "Enter your Discord webhook URL (or press Enter to skip):"
    read -r DISCORD_WEBHOOK

    echo -e "Enter the local path to your application repository (or press Enter to skip):"
    echo -e "(e.g., ../my-app-repo)"
    read -r APP_LOCAL_PATH

    echo -e "Enter your Grafana admin password:"
    read -r -s GRAFANA_PASSWORD
    echo

    if [[ -z "$GRAFANA_PASSWORD" ]]; then
        print_error "Grafana admin password cannot be empty."
    fi

    choose_mode

    # Enter or no input installs the command
    read -r -p "Install the 'fortress' command so you can run it from anywhere? [Y/n] " ANSWER || true
    INSTALL_CLI=yes
    if [[ "$ANSWER" =~ ^[Nn] ]]; then INSTALL_CLI=no; fi
}

# ============================================================
# CHOOSE MODE
# ============================================================
# Deployments, StatefulSets, DaemonSets, CronJobs and standalone pods outside platform namespaces
count_workloads() {
    {
        kubectl get deployments,statefulsets,daemonsets,cronjobs -A -o go-template='{{range .items}}{{.metadata.namespace}}{{"\n"}}{{end}}' 2>/dev/null
        kubectl get pods -A -o go-template='{{range .items}}{{if not .metadata.ownerReferences}}{{.metadata.namespace}}{{"\n"}}{{end}}{{end}}' 2>/dev/null
    } | grep -cvE "$PLATFORM_NS|^$" || true
}

choose_mode() {
    local workloads
    workloads=$(count_workloads)

    # Enter or no input accepts the recommended mode
    if [ "$workloads" -gt 0 ]; then
        echo -e "Found $workloads existing workloads in this cluster."
        read -r -p "Start in learning mode? Policies will only warn, so nothing breaks while you fix them. [Y/n] " ANSWER || true
        FORTRESS_MODE=learning
        if [[ "$ANSWER" =~ ^[Nn] ]]; then FORTRESS_MODE=enforce; fi
    else
        read -r -p "Start in enforce mode? Recommended for new clusters: insecure workloads are blocked from day one. [Y/n] " ANSWER || true
        FORTRESS_MODE=enforce
        if [[ "$ANSWER" =~ ^[Nn] ]]; then FORTRESS_MODE=learning; fi
    fi
}

# ============================================================
# ADD HELM REPOS
# ============================================================
setup_helm_repos() {
    print_step "Adding Helm repositories..."

    helm repo add kyverno https://kyverno.github.io/kyverno/ 2>/dev/null || true
    helm repo add falcosecurity https://falcosecurity.github.io/charts 2>/dev/null || true
    helm repo add grafana https://grafana.github.io/helm-charts 2>/dev/null || true
    helm repo add argo https://argoproj.github.io/argo-helm 2>/dev/null || true
    helm repo update

    print_success "Helm repositories ready."
}

# ============================================================
# INSTALL KYVERNO
# ============================================================
install_kyverno() {
    print_step "Installing Kyverno (admission control)..."

    helm upgrade --install kyverno kyverno/kyverno \
        --version "$KYVERNO_CHART_VERSION" \
        --namespace kyverno \
        --create-namespace \
        --wait \
        --timeout 10m

    if [ "$FORTRESS_MODE" = "enforce" ]; then
        print_step "Applying security policies..."
        kubectl apply -f k8s/policies/
        print_success "Kyverno installed. Security policies active."
    else
        # Blocking policies here could break existing apps before learning mode starts
        print_success "Kyverno installed. Policies will be created in learning mode with ArgoCD."
    fi
}

# ============================================================
# INSTALL FALCO
# ============================================================
install_falco() {
    print_step "Installing Falco (runtime threat detection)..."

    # Create custom tuning rules to elevate serious threats and silence noise
    cat <<EOF > falco-rules.yaml
customRules:
  fortress-tuning.yaml: |-
    # Overwrite the default rule to elevate it to CRITICAL
    - rule: Terminal shell in container
      desc: A shell was used as the entrypoint/exec point of a container with an attached terminal.
      condition: >
        spawned_process and container
        and shell_procs and proc.tty != 0
        and container_entrypoint
        and not user_expected_terminal_shell_in_container_conditions
      output: >
        CRITICAL ALERT: Interactive shell spawned in container! (user=%user.name pod=%k8s.pod.name container=%container.name command=%proc.cmdline)
      priority: CRITICAL
      tags: [container, shell, mitre_execution]
    
    # Detect reading /etc/passwd
    - rule: Fortress Read Passwd File
      desc: Detect an attempt to read /etc/passwd interactively
      condition: open_read and container and fd.name = '/etc/passwd' and proc.name in (cat, tail, head, more, less, vi, nano)
      output: "WARNING ALERT: /etc/passwd was read in a container! (user=%user.name pod=%k8s.pod.name command=%proc.cmdline)"
      priority: WARNING
      tags: [container, filesystem, mitre_credential_access]

    # Detect grep searching for passwords
    - rule: Fortress Grep Passwords
      desc: Detect grep searching for the word password
      condition: spawned_process and container and proc.name = "grep" and proc.args icontains "password"
      output: "WARNING ALERT: Suspicious grep search for 'password' in container! (user=%user.name pod=%k8s.pod.name command=%proc.cmdline)"
      priority: WARNING
      tags: [container, mitre_credential_access]

    # Silence expected K8s API connections from platform tools (Loki, Grafana, ArgoCD, Kyverno)
    - macro: user_known_contact_k8s_api_server_activities
      condition: or (k8s.ns.name in (argocd, monitoring, kyverno))
      override:
        condition: append
EOF

    if [ -n "$DISCORD_WEBHOOK" ]; then
        helm upgrade --install falco falcosecurity/falco \
        --version "$FALCO_CHART_VERSION" \
        --namespace falco \
        --create-namespace \
        -f falco-rules.yaml \
        --set driver.kind=modern_ebpf \
        --set collectors.containerEngine.engines.docker.enabled=false \
        --set collectors.containerEngine.engines.podman.enabled=false \
        --set tty=true \
        --set falcosidekick.enabled=true \
        --set falcosidekick.webui.enabled=true \
        --set falcosidekick.replicaCount=1 \
        --set falcosidekick.webui.replicaCount=1 \
        --set falcosidekick.config.discord.webhookurl="$DISCORD_WEBHOOK" \
        --set falcosidekick.config.discord.minimumpriority="warning" \
        --set falcosidekick.config.loki.hostport="http://loki-gateway.monitoring.svc.cluster.local:80" \
        --set falcosidekick.config.loki.minimumpriority="notice" \
        --set falcosidekick.config.customfields="runbook:fortressinabox.dev/runbooks" \
        --wait \
        --timeout 10m
    else
        helm upgrade --install falco falcosecurity/falco \
        --version "$FALCO_CHART_VERSION" \
        --namespace falco \
        --create-namespace \
        -f falco-rules.yaml \
        --set driver.kind=modern_ebpf \
        --set collectors.containerEngine.engines.docker.enabled=false \
        --set collectors.containerEngine.engines.podman.enabled=false \
        --set tty=true \
        --set falcosidekick.enabled=true \
        --set falcosidekick.webui.enabled=true \
        --set falcosidekick.replicaCount=1 \
        --set falcosidekick.webui.replicaCount=1 \
        --set falcosidekick.config.loki.hostport="http://loki-gateway.monitoring.svc.cluster.local:80" \
        --set falcosidekick.config.loki.minimumpriority="notice" \
        --set falcosidekick.config.customfields="runbook:fortressinabox.dev/runbooks" \
        --wait
    fi

    rm -f falco-rules.yaml

    print_success "Falco installed. Runtime monitoring active."
}

# ============================================================
# INSTALL GRAFANA + LOKI
# ============================================================
install_monitoring() {
    print_step "Installing Loki (log storage)..."

    helm upgrade --install loki grafana/loki \
        --version "$LOKI_CHART_VERSION" \
        --namespace monitoring \
        --create-namespace \
        --set loki.auth_enabled=false \
        --set loki.commonConfig.replication_factor=1 \
        --set loki.storage.type=filesystem \
        --set loki.useTestSchema=true \
        --set deploymentMode=SingleBinary \
        --set singleBinary.replicas=1 \
        --set read.replicas=0 \
        --set write.replicas=0 \
        --set backend.replicas=0 \
        --set chunksCache.enabled=false \
        --set resultsCache.enabled=false \
        --set loki.limits_config.retention_period=720h \
        --set loki.compactor.retention_enabled=true \
        --set loki.compactor.delete_request_store=filesystem \
        --wait \
        --timeout 10m

    print_step "Installing Grafana (security dashboard)..."

    kubectl create secret generic grafana-admin \
        --namespace monitoring \
        --from-literal=admin-user=admin \
        --from-literal=admin-password="$GRAFANA_PASSWORD" \
        --dry-run=client -o yaml | kubectl apply -f -

    helm upgrade --install grafana grafana/grafana \
        --version "$GRAFANA_CHART_VERSION" \
        --namespace monitoring \
        --create-namespace \
        --set admin.existingSecret=grafana-admin \
        --set admin.userKey=admin-user \
        --set admin.passwordKey=admin-password \
        --set image.tag=12.4.18 \
        --set service.type=ClusterIP \
        --set persistence.enabled=true \
        --set persistence.size=2Gi \
        --set deploymentStrategy.type=Recreate \
        --set initChownData.enabled=false \
        --set sidecar.dashboards.enabled=true \
        --set sidecar.dashboards.label=grafana_dashboard \
        --set sidecar.datasources.enabled=true \
        --set sidecar.datasources.label=grafana_datasource \
        --wait \
        --timeout 10m

    # Grafana keeps its first password on disk - the one you typed now always wins
    kubectl exec -i deploy/grafana -n monitoring -c grafana -- \
        grafana cli admin reset-admin-password --password-from-stdin <<< "$GRAFANA_PASSWORD" >/dev/null

    print_step "Importing Fortress security dashboard..."
    kubectl create configmap fortress-dashboard \
        --from-file=k8s/grafana/fortress-dashboard.json \
        --namespace monitoring \
        --dry-run=client -o yaml | kubectl apply -f -

    kubectl label configmap fortress-dashboard \
        -n monitoring \
        grafana_dashboard=1 --overwrite

    kubectl apply -f k8s/grafana/datasource-loki.yaml
    kubectl apply -f k8s/grafana/loki-network-policy.yaml

    print_success "Monitoring stack installed."
}

# ============================================================
# SCAFFOLD TRIVY (LAYER 1)
# ============================================================
scaffold_trivy() {
    print_step "Scaffolding Layer 1 (CI/CD Vulnerability Scanning)..."
    
    cp k8s/examples/example-workflow.yml ./trivy-security.yml
    
    echo -e "  ${YELLOW}➔ Created trivy-security.yml in your current directory.${NC}"
    echo -e "  ${YELLOW}➔ To enable Layer 1, move this file to YOUR application's repository (under the .github/workflows/ folder) and commit it.${NC}"
    
    print_success "Trivy workflow scaffolded."
}

# ============================================================
# INSTALL ARGOCD
# ============================================================
install_argocd() {
    print_step "Installing ArgoCD (GitOps engine)..."

    helm upgrade --install argocd argo/argo-cd \
        --version "$ARGOCD_CHART_VERSION" \
        --namespace argocd \
        --create-namespace \
        --wait \
        --timeout 10m

    print_step "Configuring ArgoCD applications..."
    
    # Apply fortress to ArgoCD in the chosen mode
    if [ "$FORTRESS_MODE" = "enforce" ]; then
        kubectl apply -f k8s/argocd/fortress-app.yaml
    else
        kubectl apply -f k8s/argocd/fortress-app-learning.yaml
    fi
    
    # Restricted project must exist before the user app references it
    kubectl apply -f k8s/argocd/user-project.yaml

    # Apply user-app injecting the repository in memory without modifying the file
    sed "s|REPLACE_ME|$GITHUB_REPO|g" \
        k8s/argocd/user-app.yaml | kubectl apply -f -

    print_success "ArgoCD installed. GitOps active."
}

# ============================================================
# SCAFFOLD TRIVY (LAYER 1)
# ============================================================
scaffold_trivy() {
    print_step "Scaffolding Layer 1 (CI/CD Vulnerability Scanning)..."
    
    if [ -n "$APP_LOCAL_PATH" ] && [ -d "$APP_LOCAL_PATH" ]; then
        mkdir -p "$APP_LOCAL_PATH/.github/workflows"
        cp k8s/examples/example-workflow.yml "$APP_LOCAL_PATH/.github/workflows/trivy-security.yml"
        echo -e "  ${YELLOW}➔ Injected trivy-security.yml directly into $APP_LOCAL_PATH/.github/workflows/${NC}"
        echo -e "  ${YELLOW}➔ Customize your deployment paths inside that file, then commit and push it.${NC}"
    else
        cp k8s/examples/example-workflow.yml ./trivy-security.yml
        echo -e "  ${YELLOW}➔ Created trivy-security.yml in your current directory.${NC}"
        echo -e "  ${YELLOW}➔ To enable Layer 1, move this file to YOUR application's repository (under .github/workflows/) and commit it.${NC}"
    fi

    print_success "Trivy workflow scaffolded."
}

# ============================================================
# INSTALL FORTRESS COMMAND
# ============================================================
install_cli() {
    FORTRESS_CMD="./fortress"
    [ "$INSTALL_CLI" = "yes" ] || return 0

    local link="$HOME/.local/bin/fortress"
    mkdir -p "$HOME/.local/bin"

    # Never replace a file or link that is not a Fortress CLI
    if [ -e "$link" ] && { [ ! -L "$link" ] || [ "$(basename "$(readlink "$link")")" != "fortress" ]; }; then
        echo -e "${YELLOW}[!]${NC} $link already exists and is not a Fortress link. Left it untouched; use ./fortress instead."
        return 0
    fi

    ln -sfn "$SCRIPT_DIR/fortress" "$link"
    case ":$PATH:" in
        *":$HOME/.local/bin:"*)
            FORTRESS_CMD="fortress"
            print_success "Installed the 'fortress' command." ;;
        *)
            echo -e "${YELLOW}[!]${NC} Installed $link, but ~/.local/bin is not in your PATH. Add it with:"
            echo -e "    echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.bashrc && source ~/.bashrc" ;;
    esac
}

# ============================================================
# PRINT FINAL SUMMARY
# ============================================================
print_summary() {
    echo -e "\n${GREEN}"
    echo "╔════════════════════════════════════════════╗"
    echo "║         FORTRESS IS ACTIVE :D              ║"
    echo "╚════════════════════════════════════════════╝"
    echo -e "${NC}"
    echo -e "Access your tools:\n"
    echo -e "  ${BLUE}Grafana Dashboard:${NC}"
    echo -e "  kubectl port-forward svc/grafana -n monitoring 3000:80"
    echo -e "  http://localhost:3000 (username: admin; use the password configured during installation)\n"
    echo -e "  ${BLUE}ArgoCD:${NC}"
    echo -e "  kubectl port-forward svc/argocd-server -n argocd 8080:443"
    echo -e "  https://localhost:8080 (username: admin)"
    echo -e "  To see your password, run:"
    echo -e "  kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath=\"{.data.password}\" | base64 -d; echo"
    echo -e "  Tip: after your first login, change it in User Info and delete that secret:"
    echo -e "  kubectl -n argocd delete secret argocd-initial-admin-secret\n"
    echo -e "  ${BLUE}Falcosidekick UI:${NC}"
    echo -e "  kubectl port-forward svc/falco-falcosidekick-ui -n falco 2802:2802"
    echo -e "  http://localhost:2802\n"
    if [ "$FORTRESS_MODE" = "enforce" ]; then
        echo -e "  ${BLUE}Fortress mode:${NC} ENFORCE (insecure workloads are blocked)"
        echo -e "  Check anytime:  $FORTRESS_CMD status\n"
    else
        echo -e "  ${BLUE}Fortress mode:${NC} LEARNING (policies warn, nothing is blocked yet)"
        echo -e "  See what to fix:          $FORTRESS_CMD audit report"
        echo -e "  When everything is fixed: $FORTRESS_CMD mode enforce\n"
    fi
    echo -e "${YELLOW}Your cluster is now protected. Stay safe.${NC}\n"
}

# ============================================================
# MAIN
# ============================================================
print_banner
preflight_checks
check_version
collect_input
setup_helm_repos
install_kyverno
install_monitoring
install_falco
install_argocd
scaffold_trivy
install_cli
print_summary
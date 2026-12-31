# What to do when Fortress sends an alert

Falco watches what happens inside your containers and sends an alert when something looks wrong. This page tells you what each alert means and what to do. You don't need to be a security expert to follow it.

Find your alert below by its name (the text after the priority, like `Critical`). If it's not listed, follow [Got an alert? Start here](#got-an-alert-start-here).

- [Terminal shell in container](#terminal-shell-in-container)
- [Drop and execute new binary in container](#drop-and-execute-new-binary-in-container)
- [Fortress Read Passwd File](#fortress-read-passwd-file)
- [Fortress Grep Passwords](#fortress-grep-passwords)
- [Contact K8S API Server From Container](#contact-k8s-api-server-from-container)
- [Clear Log Activities](#clear-log-activities)
- [Linux Kernel Module Injection Detected](#linux-kernel-module-injection-detected)

---

## Got an alert? Start here

**1. Find where it happened.** Each alert ends with the pod and namespace, for example:

```
k8s_pod_name=web-7d9f k8s_ns_name=radio-libre
```

The **Where** panel in the Grafana dashboard shows the same, for all recent alerts. If the namespace is `<NA>` (or "host / outside Kubernetes" in Grafana), the alert did not come from one of your pods. See [Alerts from outside Kubernetes](#alerts-from-outside-kubernetes).

**2. Ask your team.** Many alerts come from people doing their job, like someone opening a shell to debug. If someone on your team did it, you're done.

**3. Save what you have before changing anything.** Deleting a pod deletes its logs too.

```
kubectl logs web-7d9f -n radio-libre > web-7d9f-logs.txt
kubectl get pod web-7d9f -n radio-libre -o yaml > web-7d9f-pod.yaml
```

Then save the alerts. In Grafana, open the menu of the **Alert log** panel and choose **Inspect → Data → Download CSV**. Or, from a terminal, save the last 7 days of alerts:

```
kubectl exec -n monitoring deploy/grafana -c grafana -- wget -qO- "http://loki-gateway/loki/api/v1/query_range?query=%7Bsource%3D%22syscall%22%7D&limit=5000&start=$(date -d '-7 days' +%s)000000000" > fortress-alerts.json
```

Loki keeps alerts for 30 days.

**4. Stop it.** Delete the pod:

```
kubectl delete pod web-7d9f -n radio-libre
```

If the pod belongs to a Deployment, Kubernetes starts a new one from your image, so anything an attacker changed inside the old pod is gone. Data on persistent volumes stays, so check it too.

To keep the app stopped, run `kubectl scale deploy web -n radio-libre --replicas=0`. If ArgoCD deploys the app, it puts it back within seconds: set `replicas: 0` in your Git repository instead.

**5. Clean up.** Assume the attacker saw everything the pod could see:

- Change the passwords, API keys and tokens that app used (its Kubernetes Secrets and anything in its environment variables).
- Look at how they got in: an old image, a vulnerable library, an exposed admin page. Rebuild the image and check the Trivy scan.

**Need help?** Access Now's [Digital Security Helpline](https://www.accessnow.org/help/) helps civil society organizations, journalists and human rights defenders for free, 24/7, in 10 languages including Spanish.

---

## Terminal shell in container

**What it means:** someone opened an interactive shell (like `sh` or `bash`) inside one of your containers.

**Is it normal?** Yes, if someone on your team ran `kubectl exec -it`. Your app itself should never do this.

**What to do:** if nobody on your team did it, treat it as an attack: someone can run commands inside your app. Follow all the steps in [Start here](#got-an-alert-start-here).

## Drop and execute new binary in container

**What it means:** a program that was not in your image was downloaded or created, and then run.

**Is it normal?** Rarely. Some apps download plugins when they start. Fortress makes the container's filesystem read-only, so the program was probably written to a volume like `/tmp`.

**What to do:** if you don't recognize it, follow [Start here](#got-an-alert-start-here). The alert shows the program's path (`proc_exepath`). Write it down before you delete the pod.

## Fortress Read Passwd File

**What it means:** someone read `/etc/passwd` from a terminal inside a container. It lists the users of the system, and it's one of the first things an attacker looks at.

**Is it normal?** Only if someone on your team was debugging.

**What to do:** check for a [Terminal shell in container](#terminal-shell-in-container) alert around the same time. If nobody on your team did it, follow [Start here](#got-an-alert-start-here).

## Fortress Grep Passwords

**What it means:** someone searched for the word "password" inside a container. They are looking for credentials.

**Is it normal?** Almost never.

**What to do:** follow [Start here](#got-an-alert-start-here), and change every password and key that app could reach, even if you don't think they were found.

## Contact K8S API Server From Container

**What it means:** a container talked to the Kubernetes API, the service that controls the whole cluster.

**Is it normal?** Yes, for tools that manage the cluster, like operators and controllers. No, for a website or a normal app.

**What to do:** if it's your own app, find out why. If it doesn't need the API, add this to its pod spec so it doesn't get a token:

```yaml
automountServiceAccountToken: false
```

If you don't know the app that did it, follow [Start here](#got-an-alert-start-here).

## Clear Log Activities

**What it means:** log files were deleted or emptied inside a container.

**Is it normal?** Sometimes. Some apps rotate their own logs.

**What to do:** if it's unexpected, someone may be hiding what they did. Fortress keeps its alerts in Loki, so they are still there. Look at what other alerts came from the same pod before this one, then follow [Start here](#got-an-alert-start-here).

## Linux Kernel Module Injection Detected

**What it means:** something loaded a module into the Linux kernel.

**Is it normal?** It depends on where it came from:

- **Namespace `<NA>`:** it came from the machine itself, not from a pod. This is common when Kubernetes runs on WSL, or on a machine that also runs Docker or kind: they load network modules when they start. See [Alerts from outside Kubernetes](#alerts-from-outside-kubernetes).
- **A pod namespace:** this is serious. Loading kernel modules needs privileges that Fortress blocks, so it should not be possible. Follow [Start here](#got-an-alert-start-here) and check the node.

---

## Alerts from outside Kubernetes

Falco watches the whole Linux kernel, not only your pods. When an alert says `k8s_ns_name=<NA>`, the process was not in a Kubernetes pod. It came from:

- **WSL:** all WSL distros, and Docker Desktop, share one kernel. Containers started by Docker or kind in another distro show up here.
- **Linux with Docker or kind:** containers that Kubernetes doesn't manage.
- **The machine itself:** system tools like `modprobe` or `iptables`.

On a machine that only runs Kubernetes, these alerts are rare and worth checking. On a laptop or a machine with Docker, kind or WSL, most of them are expected.

## Alert in Discord but not in Grafana

On WSL or a laptop, after the machine sleeps or WSL restarts, Falco can keep stamping events with an old time, hours behind the clock. Discord still gets the alert (its `time` field shows that old time), but Loki rejects entries that old, so Grafana never shows them.

Restart Falco so it reads the clock again:

```bash
kubectl delete pod -n falco -l app.kubernetes.io/name=falco
```

The next alerts reach Grafana. The ones sent before the restart are only in Discord.

## Other alerts

Falco has many more rules. The [Falco rules repository](https://github.com/falcosecurity/rules) describes each one. For any alert, the steps in [Start here](#got-an-alert-start-here) are a safe place to begin.

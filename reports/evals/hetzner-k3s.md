# `crystal-verifier` Evaluation: `vitobotta/hetzner-k3s`

## 1. Metadata & Setup

| Field | Value |
| --- | --- |
| **Target repository** | `vitobotta/hetzner-k3s` (~3.7k stars) |
| **Local path** | `/home/antigravity/evals/vitobotta__hetzner-k3s` |
| **Target commit** | `7250bd1` (`Update star history chart`) |
| **`.cr` files under `src/`** | `187` |
| **LOC under `src/`** | `14,726` |
| **Entrypoint** | `src/hetzner-k3s.cr` |
| **Crystal version** | `Crystal 1.22.3 (2026-11-13)` |
| **Lean version** | `Lean 4.16.0` |
| **`crystal-verifier` commit** | `efe5561` (`F4: counterexample repro generator, Array/Hash pure emitter, and diff-test`) |
| **Manifest** | `/home/antigravity/evals/vitobotta__hetzner-k3s/formal/verifier.toml` |

**Build notes:** `src/hetzner-k3s.cr` type-checks cleanly under Crystal 1.22.3 with `crystal build --no-codegen src/hetzner-k3s.cr` (0 errors, 22 deprecation warnings for `Time.monotonic` → `Time.instant`). No `eval_driver.cr` workaround was needed.

**Actual top-level namespaces matched in `formal/verifier.toml`:** `Configuration*`, `Cluster*`, `FirewallManager` (top-level class in `src/cluster/firewall_manager.cr`), `Hetzner*`, `Kubernetes*`, `K3s`, `GVisor*`, `GitHubApi` (note capital `H`, lowercase `pi`), and `Util*`. `shared_roots` covered the 8 `spawn` owners plus `Hetzner::Client`, `K3s`, `Util::SSH`, `Util::SSHKeyEnv`, and `Configuration::SecretEnvironment`.

---

## 2. Tool & Signal/Noise Benchmark

### CIR Extraction, Sweep, Check & Emit-Lean

| Metric / Command | Time | Result |
| --- | --- | --- |
| `extract --no-cache -o /tmp/hk3s_cir.json` | `23.863s` | `270` types, `2,910` functions, `0` diagnostics, `drift=85b0d6883fea`, `19M` JSON |
| `extract -o /tmp/hk3s_cir_cached.json` (2nd run) | `24.657s` | `270` types, `2,910` functions, `0` diagnostics, `drift=85b0d6883fea` (did not hit cache) |
| `sweep -o /tmp/hk3s_sweep.json` (warm CIR cache) | `5.984s` | `24` diagnostics (`MT001_MULTIWORD_TEARING`: 12, `MT000_CHANNEL_ALIAS_AFTER_SEND`: 11, `MT002_COLLECTION_RACE`: 1; `MT003`–`MT008`, `MG*`, `SG*`: 0) |
| `check --slice k3s_gvisor --format=json` (warm cache — **ignored `--slice`**) | `122.297s` | `total_vcs=160`, `discharged=19` (`11.9%`), `gaps=909` (`141` unique failed VCs + `768` `"unknown"` Lean errors; `739` `Decidable`/`Repr ?m`), `Tier A=72`, `Tier B=837` |
| `check --slice util --format=json` (warm cache — **ignored `--slice`**) | `122s` (est. same run) | Identical output (`160` VCs, `19` discharged, `909` gaps, `Tier A=72`, `Tier B=837`) |
| `check --slice k3s_gvisor --no-cache --format=agent` | `60.406s` | `total_vcs=1`, `discharged=0` (`0%`), `gaps=6` (`1` VC `AddChecked` + `5` `"unknown"`), `Tier A=0`, `Tier B=6` |
| `check --slice util --no-cache --format=agent` | `49.499s` | `total_vcs=5`, `discharged=0` (`0%`), `gaps=12` (`5` VCs + `7` `"unknown"`), `Tier A=1`, `Tier B=11` |
| `check --slice config_validators --no-cache --format=agent` | `45.049s` | `total_vcs=7`, `discharged=1` (`14.3%`), `gaps=186` (`6` VCs + `180` `"unknown"`), `Tier A=0`, `Tier B=186` |
| `emit-lean --namespace K3sGVisor` | `~2s` | `85` types, `97` funcs (`185` skipped types, `2,813` skipped funcs); **`lake env lean` succeeded: 0 errors, 1 warning** (`unused variable self`) |
| `emit-lean --namespace Configuration::Validators::PortRange` | `~2s` | Same `85`/`97` (ignored `--slice`); `lake env lean` failed with **2 errors** (`unexpected token '::'` on `namespace` / `end` lines only) |
| `repro --vc vc_Hetzner_K3s_CLI_Create_Flags___help___0_not_nil_checked` | `<1s` | `NEEDS_HARNESS` (macro-generated `Admiral::Command` getter) |
| `repro --vc vc_Hetzner_Instance_Create_retry_delay_seconds_0_sub_checked` | `<1s` | `NEEDS_HARNESS` — **accurately decoded `attempts = -2147483648_i32 (Int32::MIN)`**, confirmed real `OverflowError` via `crystal eval` |

### Full-Run (`160` VCs) Gap Breakdown by Op & Tier

- **All `909` gaps:** `unknown`: `768` (`739` contain `Decidable` or `Repr ?m`), `NotNilChecked`: `71`, `AddChecked`: `29`, `ArrayIndexSignedChecked`: `25`, `SubChecked`: `7`, `UnionDowncastChecked`: `7`, `MulChecked`: `1`, `NegChecked`: `1` (`142` unique `vc_id`s including `"unknown"`).
- **`Tier A` (`72` gaps):** `NotNilChecked`: `50`, `AddChecked`: `10`, `ArrayIndexSignedChecked`: `7`, `SubChecked`: `4`, `MulChecked`: `1`.

### False-Positive / False-Negative Analysis

- **`sweep` — `MT001_MULTIWORD_TEARING` (12 total: 1 TP, 11 FP):**
  - **TP:** `Hetzner::Client#@rate_limited_until : Time?` (`32 bytes > 8`) — locked write (`src/hetzner/client.cr:191-195`) vs unlocked read (`src/hetzner/client.cr:203`).
  - **FP (11):** DTO/model ivars populated once via `JSON::Serializable` / `YAML::Serializable` (`ExternalNode#@robot_server_number`, `Ipv4#@network`, `Ipv6#@blocked`, `LoadBalancer::Target#@use_private_ip`, `Pagination#@next_page`, `Pagination#@previous_page`, `PublicNet#@enabled`, `VolumeMount#@readOnly`), `Instance::Create#@readiness_poll` / `@readiness_timeout`, and `Kubernetes::Software::GVisor#@rollout`.
- **`sweep` — `MT000_CHANNEL_ALIAS_AFTER_SEND` (11 total: 0 confirmed TP, 11 FP):**
  - **7/11** flag `Channel(...)` instances themselves (`outcomes`, `channel`, `completed_channel`, `done`) as unsynchronized mutable aliases, even though `Channel` is a thread-safe synchronization primitive.
  - **2/11** flag `workers` in `src/kubernetes/worker/setup.cr:38` (mutated inside `mutex.synchronize` at line 42 and read at line 62 after `worker_count.times { outcomes.receive }` join barrier).
  - Remaining 2 flag immutable-after-spawn `first_master_instance` (`worker/setup.cr:38`) and exception object `e` (`cluster/delete.cr:257`).
- **`sweep` — `MT002_COLLECTION_RACE` (1 total: 1 latent/test-helper race):**
  - `Configuration::SecretEnvironment.values=:values` (`empty?`) mutates `@@dot_env` without a lock, though `values=` is commented `# For specs.` (`src/configuration/secret_environment.cr:99`).
- **`sweep` — False Negatives (missed real MT bugs):**
  - `src/cluster/create.cr:203`: unsynchronized `instances << outcome` inside `spawn` (likely missed because `instances` is a private getter over `@instances`, not a local captured by `spawn`).
  - `src/k3s.cr:200-215`: unsynchronized lazy init of `@@k3s_token`.
  - `src/util/ssh_key_env.cr:56,63,68-70`: unsynchronized lazy init of `@@private_key_path` / `@@public_key_path`.
- **`check` — Notable FPs:**
  - `768/909` full-run gaps (`84.5%`), `180/186` `config_validators` gaps (`96.8%`), `7/12` `util` gaps, and `5/6` `k3s_gvisor` gaps are Lean `failed to synthesize Decidable` / `Repr ?m` synthesis errors misclassified as `"vc_id": "unknown"` Tier B gaps.
  - Many `Tier A` `NotNilChecked` gaps come from macro-generated `Admiral::Command` `Flags#*` getters (`file: ""`, line 8).
  - `Cluster::Delete#detect_external_node_names` (`src/cluster/delete.cr:413`): `lines[0]` flagged despite `lines.size > 1 &&` guard on the same line.
  - `Cluster::Run#print_execution_summary` (`src/cluster/run.cr:314`): `total - failed.size` guarded by caller (`total == instances.size >= failed.size`).

---

## 3. Bug Table (Top 15 Verified Bugs, P0 → P4)

| ID | Severity | Mode | Source | File:Line | Verified? | Description | Impact |
| --- | --- | --- | --- | --- | --- | --- | --- |
| HK3S-01 | P1 | ST | Audit | `src/kubernetes/util.cr:61-63` | Yes (`repro_st.cr`) | `kubernetes_component_args_list` interpolates component args verbatim into double-quoted `"--<group>-arg \"#{arg}\""` with zero escaping. | Arbitrary root shell command execution on every master/worker node via `kubelet_args`, `kube_proxy_args`, `kube_api_server_args`, etc. |
| HK3S-02 | P1 | ST | Audit | `src/kubernetes/script/labels_and_taints_generator.cr:80-82` | Yes (`repro_st.cr`) | `escape` only replaces `"` (`gsub("\"", "\\\"")`), leaving `$`, `` ` ``, `\`, and newlines active inside double quotes; `labels.cr`/`taints.cr` do not reject them. | Arbitrary root command execution on provisioned nodes via `$(...)` or `` `...` `` in pool labels/taints (`master_install_script.sh:273`, `worker_install_script.sh:238`). |
| HK3S-03 | P1 | ST | Audit | `src/kubernetes/util.cr:43-46` | Yes (`repro_st.cr`) | `apply_manifest_from_url` interpolates unvalidated `crd_manifest_url` (`system_upgrade_controller.cr:35-36`) unquoted into `kubectl apply -f #{url}` run via `bash`. | Local shell command injection with `HCLOUD_TOKEN` and `KUBECONFIG` in environment. |
| HK3S-04 | P1 | ST | Audit | `src/kubernetes/util.cr:23-41` | Yes (`repro_st.cr`) | `apply_manifest_from_yaml` and `apply_manifest_server_side` embed YAML inside a fixed `<<-'EOF'` bash heredoc. | Any line equal to `EOF` (e.g., from fetched remote manifest at `system_upgrade_controller.cr:40-42`) breaks out and runs local shell commands with `HCLOUD_TOKEN`. |
| HK3S-05 | P1 | ST | Audit | `src/kubernetes/kubeconfig_manager.cr:128` | Yes (`repro_st.cr`) | `switch_to_context` interpolates `context_name` unquoted into `kubectl config use-context #{context_name}` (unlike line 93 and `Kubernetes::Util#switch_to_context:102`). | Local shell command injection with `HCLOUD_TOKEN` if a master server/context name contains shell metacharacters. |
| HK3S-06 | P1 | MT | Audit | `src/cluster/create.cr:202-204` | Yes (`repro_mt.cr`, `repro_mt_extra.cr`) | `instances << outcome` runs unsynchronized across spawned fibers AND after `outcomes.send(nil)` (also `semaphore.receive` runs before push). | Corrupted `@instances` array (`1/200` trials under `CRYSTAL_WORKERS=4`) and missing master(s) when `master_created_instances` configures the firewall (`2000/2000` trials with yield). |
| HK3S-07 | P1 | MT | Sweep (`MT001`) | `src/hetzner/client.cr:203` | Yes (source + `sizeof(Time?)=32`) | `@rate_limited_until : Time?` (32 bytes) is written under `mutex` (`lines 191-195`) but read unlocked in `wait_out_rate_limit`; `@locations`/`@instance_types`/`@headers` also unguarded (`lines 41-47, 177-181`). | Unsynchronized multi-word data race on shared `Hetzner::Client` under multi-worker MT execution (`0` torn reads observed in 2M x86_64 loop; UB under TSan/weak memory ordering). |
| HK3S-08 | P1 | ST | Audit | `src/hetzner/instance/create.cr:323` | Yes (`repro_st.cr`) | `internal_ip, external_ip = result.output.split("\n")` assumes at least 2 lines from `kubectl get nodes` jsonpath output. | Unhandled `IndexError: Index out of bounds` on empty output or private-only nodes with only `InternalIP` (no newline). |
| HK3S-09 | P2 | ST | Audit | `src/hetzner/instance/cloud_init_generator.cr:166-168` | Yes (`repro_fix.cr`) | `tailscale.auth_key` is only checked with `starts_with?("tskey-")` (`tailscale.cr:38`) and interpolated raw into a cloud-init YAML block scalar. | Newline + dedented YAML injects arbitrary `write_files` entries (e.g., `/etc/cron.d/*`) executed as root on every node. |
| HK3S-10 | P2 | ST | Audit | `src/configuration/validators/external_node_pool.cr:46` | Yes (`repro_st.cr`) | `(1..pool.instance_count).to_a` executes even after line 37 already recorded `instance_count != external_config.nodes.size`. | Misconfigured large `instance_count` triggers massive allocation / OOM crash instead of a validation error (`5_000_000` allocates ~19 MiB in `3.6s`). |
| HK3S-11 | P2 | MT | Audit | `src/k3s.cr:200-215` | Yes (`repro_mt.cr`) | `@@k3s_token` is read and lazily assigned without a mutex around the check-then-set and SSH retries. | Concurrent callers can generate conflicting random k3s tokens (`43/50` trials with 4 concurrent fibers) or duplicate master SSH reads. |
| HK3S-12 | P2 | ST | Audit | `src/configuration/validators/networking_config/metadata_service.cr:23` | Yes (`repro_st.cr`) | Regex `/^v?(\d+)\.(\d+)/` captures unbounded digits and calls `.to_i` without rescue (same pattern in `cilium_mtu.cr:104`). | Unhandled `ArgumentError: Invalid Int32` crash on `chart_version: "v9999999999.0"` instead of validation error. |
| HK3S-13 | P2 | ST | Audit | `src/hetzner/client.cr:220-241` | Yes (source audit) | `with_rate_limit` loops `while true` on HTTP 429 with no max retries/deadline, and `with_network_retry` retries non-idempotent `POST`/`DELETE` on `IO::TimeoutError`/`IO::Error`. | Indefinite hang on sustained 429s; timed-out `POST /servers` can create duplicates or hit `uniqueness_error`, which `hetzner/instance/create.cr:152` retries forever. |
| HK3S-14 | P3 | ST | Audit | `src/hetzner/client.cr:217` | Yes (`repro_st.cr`) | `Time.unix(reset_timestamp)` on unvalidated `RateLimit-Reset` header (same in `src/github_api.cr:46` for `X-RateLimit-Reset`). | Unhandled `OverflowError` (`Int64::MAX`) or `ArgumentError` (`999999999999999`) crashes rate-limit handling instead of clamping/omitting reset time. |
| HK3S-15 | P3 | ST | VCGen+Repro | `src/hetzner/instance/create.cr:24` | Yes (`repro` + `crystal eval`) | `Hetzner::Instance::Create.retry_delay_seconds(attempts)` computes `attempts - 1` before `.clamp(0, 6)`. | Unhandled `OverflowError: Arithmetic overflow` if called directly with `Int32::MIN`. |

### Additional Lower-Severity Notes (outside top 15)

- `src/util/ssh_key_env.cr:56,63,68-70,99` — unsynchronized `@@private_key_path` / `@@public_key_path` memoization and non-atomic check-then-write in `write`.
- `src/util/ssh.cr:69` — `File.read(public_ssh_key_path).split[1]` raises `IndexError` on empty/single-token key files (verified in `repro_fix.cr`; flagged by `check --slice util` as `B_internal`).
- `src/configuration/validators/external_node_pool.cr:59` — `/^[a-z_][a-z0-9_-]*$/` uses `$`, which in Crystal/PCRE2 accepts a trailing `\n` (`"root\n"` matches; interior `"root\n-oProxyCommand=id"` is rejected).
- `src/configuration/validators/node_pool_config/instance_count.cr:14` — skips worker pools, allowing negative `instance_count`; `PlacementGroupManager#group_count_for` (`src/cluster/placement_group_manager.cr:69`) returns `1` for `<= 0`.
- `src/cluster/delete.cr:413` — `lines[1..] if lines.size > 1 && lines[0].includes?("NAME")` fails to strip `"NAME"` when `kubectl` outputs only the header line; line 425 interpolates `node_name` unquoted.
- `src/kubernetes/kubeconfig_manager.cr:26` — naive `.gsub("default", @settings.cluster_name)` on raw k3s kubeconfig (risks corrupting certs/keys if that substring appears in base64).
- `src/cluster/run.cr:84` — `File.read(script_path)` reads the entire file into memory before `validate_payload_size` checks the 90 KB limit.
- `src/util/shell.cr:56` — `status.success? ? stdout.to_s : stderr.to_s` drops stdout error output on failed commands.
- `src/hetzner/instance/cloud_init_generator.cr:305` — `generate_packages_str` single-quotes `additional_packages` without escaping `'`.
- `src/gvisor_channel.cr:50`, `src/gvisor_releases.cr:118`, `src/kubernetes/gvisor_plan.cr:98` — unbounded `\d+` + `.to_i` on external version/revision strings.
- `src/configuration/models/networking_config/cni_config/cilium_mtu.cr:54` — negative `MTU` in custom Helm values file is silently treated as auto-detect instead of rejected.

---

## 4. Repro Evidence Snippets

All scripts were saved locally under `/home/antigravity/evals/vitobotta__hetzner-k3s/` (`repro_st.cr`, `repro_fix.cr`, `repro_mt.cr`, `repro_mt_extra.cr`) and run with Crystal 1.22.3. (Script header numbers reflect discovery order: `REPRO 1–5` → `HK3S-01..05`, `MT A/A2` → `HK3S-06`, `MT B2` → `HK3S-07`, `REPRO 8` → `HK3S-08`, `REPRO 11b` → `HK3S-09`, `REPRO 10` → `HK3S-10`, `MT C` → `HK3S-11`, `REPRO 13` → `HK3S-12`, `REPRO 15` → `HK3S-14`.)

**Single-threaded repros (`crystal run repro_st.cr`):**
```text
=== REPRO 1: Kubernetes::Util.kubernetes_component_args_list shell injection ===
rendered: " --kubelet-arg \"foo=$(touch /tmp/hk3s_pwn)\" "

=== REPRO 2: LabelsAndTaintsGenerator.build_labels incomplete escaping ===
label: --node-label "app=$(id)"
taint: --node-taint "k=`id`:NoSchedule"

=== REPRO 3 & 4: apply_manifest_from_url & apply_manifest_from_yaml heredoc breakout ===
captured bash command:
kubectl apply -f https://example.com/crd.yaml; echo PWNED
captured bash command:
kubectl apply -f  - <<-'EOF'
kind: ConfigMap
EOF
echo PWNED
#
EOF

=== REPRO 5: KubeconfigManager#switch_to_context unquoted context_name ===
rendered cmd: KUBECONFIG=/tmp/kc kubectl config use-context cluster; echo PWNED

=== REPRO 8: hetzner/instance/create.cr:323 split('\n') IndexError ===
output="" -> RAISED IndexError: Index out of bounds
output="10.0.0.2" -> RAISED IndexError: Index out of bounds

=== REPRO 10: external_node_pool.cr:46 (1..instance_count).to_a memory blowup ===
allocated Array size=5000000 (~19 MiB) in 3644.9ms

=== REPRO 13: MetadataService / CiliumMTU unbounded .to_i Overflow/ArgumentError ===
MetadataService#validate RAISED ArgumentError: Invalid Int32: "9999999999"
CiliumMTU.wireguard_overhead RAISED ArgumentError: Invalid Int32: "9999999999"

=== REPRO 15: Hetzner::Client.rate_limit_wait / GitHubApi.rate_limit_reason Time.unix crash ===
Hetzner::Client.rate_limit_wait("9223372036854775807") RAISED OverflowError: Arithmetic overflow
Hetzner::Client.rate_limit_wait("999999999999999") RAISED ArgumentError: Invalid time: seconds out of range
GitHubApi.rate_limit_reason RAISED ArgumentError: Invalid time: seconds out of range
```

**YAML injection & `ssh.cr:69` repros (`crystal run repro_fix.cr`):**
```text
=== REPRO 9b: PCRE2 ^...$ vs \A...\z on trailing newline ===
user="root\n": /^[a-z_][a-z0-9_-]*$/ => true, /\A...\z/ => false
user="root\n-oProxyCommand=id": /^[a-z_][a-z0-9_-]*$/ => false, /\A...\z/ => false

ssh.cr:69 public key single-token:
RAISED IndexError: Index out of bounds

=== REPRO 11b: Tailscale auth_key YAML injection ===
validator errors: []
parsed write_files count=2
parsed write_files[1]={"path" => "/run/tailscale-authkey", "content" => "* * * * * root id", "permissions" => "0600"}
```

**Multi-threaded repros (`CRYSTAL_WORKERS=4 crystal run repro_mt.cr` & `repro_mt_extra.cr`):**
```text
=== MT REPRO A: Cluster::Create#create_instances_concurrently (lines 202-204) ===
200 trials: missing_masters=0 (outcomes before push), array_corruptions=1

=== MT REPRO A2: outcomes.send(nil) before instances << outcome (missing master) ===
2000 trials: missing_masters=2000/2000

=== MT REPRO B2: Hetzner::Client#@rate_limited_until 32-byte torn read ===
sizeof(Time?)=32, sizeof(Time)=24
torn 32-byte Time? reads observed across 2M writes: 0

=== MT REPRO C: K3s.@@k3s_token (lines 200-215) check-then-set race ===
50 trials with 4 concurrent callers: conflicting_token_sets=43/50
```

**VCGen + Repro confirmation (`crystal eval`):**
```text
Hetzner::Instance::Create.retry_delay_seconds(Int32::MIN) # => RAISED OverflowError: Arithmetic overflow
```

---

## 5. Concrete `crystal-verifier` Lessons & Improvement Ideas

1. **Fix `--slice` ignoring the warm CIR cache (`src/cli.cr:286,295,685,694`):** `load_cir_cached` returns the full cached `CIR::Module` without filtering by `slice_manifest`, so both `check --slice` and `emit-lean --slice` silently run on all targets when cache is warm (e.g., `k3s_gvisor` and `util` both ran `160` VCs / `122s` instead of `1` VC / `5` VCs). Key the cache by slice hash or filter `mod` post-load.
2. **Fix `extract` cache reuse:** `extract` took `24.657s` vs `23.863s` cold (`--no-cache`), while `sweep` finished in `5.984s` using the cache. `extract` should reuse the cache when `--no-cache` is omitted.
3. **Fix Lean `Decidable`/`Repr ?m` synthesis errors in `VCGen`:** These errors accounted for **768/909** (`84.5%`) of full-run gaps, **180/186** (`96.8%`) in `config_validators`, and **5/6** in `k3s_gvisor`, drowning real VCs under `"vc_id": "unknown"`. Also separate Lean compile errors from real VC failures in `failed_vcs`.
4. **Normalize Crystal `::` → Lean `.` in `emit-lean --namespace`:** `Configuration::Validators::PortRange` emitted illegal Lean syntax (`2` errors) — the only reason it failed to compile. With a valid namespace (`K3sGVisor`), all **85 types and 97 functions** type-checked with **0 errors**.
5. **Eliminate `MT000` & `MT001` false positives in `sweep`:**
   - Exempt `Channel(*)` instances from `MT000_CHANNEL_ALIAS_AFTER_SEND` (eliminates `7/11` `MT000` noise immediately).
   - Recognize `mutex.synchronize` writes and `N.times { ch.receive }` join barriers in `MT000` (`worker/setup.cr:38`).
   - Treat `JSON::Serializable` / `YAML::Serializable` DTO fields written only during deserialization as read-only for `MT001_MULTIWORD_TEARING` (eliminates `~10/12` `MT001` noise while keeping the real `Hetzner::Client#@rate_limited_until` TP!).
6. **Close `sweep` false negatives on shared ivars/class vars:** Track `Array#<<` / mutation inside `spawn` when reached via ivar getters (`Cluster::Create#instances << outcome` at `src/cluster/create.cr:203`) and unsynchronized class-var lazy initialization (`@@k3s_token`, `@@private_key_path`).
7. **Fix `decoded_counterexample` for `NotNilChecked`:** Currently sets `name` to the full multi-line Lean message and labels `0x0#1` as `Int1::MAX`.
8. **Auto-run `repro` for pure static class methods & filter `Admiral::Command` macro getters:** `Hetzner::Instance::Create.retry_delay_seconds(attempts : Int32)` returned `NEEDS_HARNESS` despite being a pure 1-arg static method. Excluding macro-generated `Flags` getters (`file == ""`) removes the bulk of `Tier A` `NotNilChecked` noise.
9. **Propagate `File.read` taint in `BoundaryTaint`:** `Util::SSH.calculate_fingerprint` (`src/util/ssh.cr:69`) was a real `IndexError` caught by `check --slice util`, but demoted to `B_internal`.
10. **Add CLI/infra security checks:** The highest-severity real bugs in `hetzner-k3s` (8 P1s, including 5 shell injections) were outside current arithmetic/nil/MT checks. A lightweight pass flagging unquoted/under-escaped interpolation into `Process.run("bash", ...)`, fixed heredoc delimiters (`<<-'EOF'`), raw YAML interpolation, `String#to_i` on unbounded `\d+` regex captures, `Time.unix(...)` on parsed headers, and 2-tuple destructuring of `String#split` would dramatically boost real-world precision on Crystal CLI tools.

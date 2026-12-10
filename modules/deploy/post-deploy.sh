# comin's postDeploymentCommand. It records the deployment and runs the
# health check in its own unit, so a rollback isn't killed if comin restarts
# itself, and waits for it to finish, rollback included. comin deploys
# nothing else until this returns, so the check tests the system it was
# started for, and a rollback never lands under a newer deployment.
mkdir -p "$RUN_DIR" "$STATE_DIR"
# The system comin deployed. It applies the deploy branch through its own
# profile, with switch, or with boot when the new system's switch inhibitors
# (such as its k3s version) differ from the running one's: then the system
# is the bootloader's default and runs only after a reboot. It applies the
# testing branch with test, which leaves its profile alone.
profile=/nix/var/nix/profiles/system-profiles/comin
system=$(readlink -f /run/current-system)
if [ "${COMIN_GIT_REF:-}" = "origin/$(setting .branch)" ] && [ -e "$profile" ]; then
  system=$(readlink -f "$profile")
fi
jq -n \
  --arg sha "${COMIN_GIT_SHA:-}" \
  --arg ref "${COMIN_GIT_REF:-}" \
  --arg status "${COMIN_STATUS:-}" \
  --arg error "${COMIN_ERROR_MSG:-}" \
  --arg system "$system" \
  --argjson at "$(date +%s)" \
  '{$sha, $ref, $status, $error, $system, $at}' >"$RUN_DIR/deployment.json"
if [ "${COMIN_STATUS:-}" = "done" ]; then
  cp "$RUN_DIR/deployment.json" "$STATE_DIR/deployed.json"
fi
echo "deployment of ${COMIN_GIT_SHA:-?} from ${COMIN_GIT_REF:-?}: ${COMIN_STATUS:-?}"

systemctl start --no-block nixhost-deploy-lag.service || true
systemctl start --no-block nixhost-reboot-detect.service 2>/dev/null || true

# check_running: the health check, or the confirmation its success starts
# with ethpandaops.reboot.trial, has a job, queued or running. A failure to
# ask, such as while a rollback re-executes systemd, counts as running.
check_running() {
  local jobs
  ! jobs=$(systemctl list-jobs --no-legend nixhost-health-check.service nixhost-boot-switched.service 2>/dev/null) ||
    [ -n "$jobs" ]
}

if [ -n "$(setting .healthCheck.enable)" ]; then
  # One started by hand finishes first, so a start below runs a new check
  # rather than joining it.
  while check_running; do sleep 5; done
  # systemctl's wait ends early if a rollback re-executes systemd, so wait
  # for the job to go too.
  systemctl start nixhost-health-check.service || true
  while check_running; do sleep 5; done
fi

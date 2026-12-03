#!/bin/bash
set -Eeuo pipefail
umask 077

result=${TKL_TEST_RESULT:?TKL_TEST_RESULT is required}
app_password=${TKL_TEST_APP_PASS:?TKL_TEST_APP_PASS is required}
source_file=/usr/local/share/turnkey-gitlab/source
expected_root_email=admin@example.invalid
fixture="turnkey-v19-$(date +%s)-$$"
token="tkl$(openssl rand -hex 20)"
work=$(mktemp -d /tmp/gitlab-v19.XXXXXXXX)
cookie=$work/cookie
page=$work/page
project_id=
key_id=
ruby=
phase=initialization

mark_phase() {
    phase=$1
    printf 'phase=%s\n' "$phase"
}

fail() {
    printf 'error phase=%s message=%s\n' "$phase" "$1" >&2
    exit 1
}

report_error() {
    local status=$1
    local line=$2

    trap - ERR
    printf 'error phase=%s status=%s line=%s\n' \
        "$phase" "$status" "$line" >&2
    exit "$status"
}

trap 'report_error "$?" "$LINENO"' ERR

base=$(sed -n "s/^external_url '\([^']*\)'.*/\1/p" /etc/gitlab/gitlab.rb)
scheme=${base%%://*}
host=${base#*://}
host=${host%%/*}
host=${host%%:*}
if [[ $scheme == https ]]; then
    port=443
else
    port=80
fi
curl_local=(curl --insecure --silent --show-error --resolve "$host:$port:127.0.0.1")

json_field() {
    python3 -c '
import json
import sys

value = json.load(sys.stdin)[sys.argv[1]]
if value is None or value is False:
    raise SystemExit(1)
print(value)
' "$1"
}

authenticate_root() {
    local csrf state user

    for state in "$cookie" "$page"; do
        if [[ -e $state ]]; then
            find "$state" -maxdepth 0 -type f -delete
        fi
    done
    "${curl_local[@]}" --fail --cookie-jar "$cookie" \
        "$base/users/sign_in" >"$page" || return
    csrf=$(sed -n \
        's/.*name="authenticity_token" value="\([^"]*\)".*/\1/p' \
        "$page")
    [[ -n $csrf ]] || return
    "${curl_local[@]}" --fail --location --cookie "$cookie" \
        --cookie-jar "$cookie" \
        --data-urlencode "authenticity_token=$csrf" \
        --data-urlencode 'user[login]=root' \
        --data-urlencode "user[password]=$app_password" \
        --data-urlencode 'user[remember_me]=0' \
        "$base/users/sign_in" >"$page" || return
    user=$("${curl_local[@]}" --fail --cookie "$cookie" \
        "$base/api/v4/user") || return
    [[ $(json_field username <<<"$user") == root &&
        $(json_field email <<<"$user") == "$expected_root_email" ]]
}

cleanup() {
    set +e
    trap - ERR
    if [[ -n $key_id ]]; then
        "${curl_local[@]}" --request DELETE \
            --header "PRIVATE-TOKEN: $token" \
            "$base/api/v4/user/keys/$key_id" >/dev/null
    fi
    if [[ -n $project_id ]]; then
        "${curl_local[@]}" --request DELETE \
            --header "PRIVATE-TOKEN: $token" \
            "$base/api/v4/projects/$project_id" >/dev/null
    fi
    gitlab-rails runner \
        "item = PersonalAccessToken.find_by_token('$token'); item.revoke! if item" \
        >/dev/null 2>&1
    if [[ $ruby == /tmp/gitlab-v19-background-job.*.rb ]]; then
        rm -f -- "$ruby"
    fi
    find "$work" -depth -delete
}
trap cleanup EXIT

mark_phase appliance-contract
for unit in gitlab-runsvdir.service postfix.service; do
    systemctl --quiet is-active "$unit"
    systemctl --quiet is-enabled "$unit"
done
for component in nginx postgresql redis sidekiq gitaly puma; do
    gitlab-ctl status "$component" | grep -Fq "run: $component:"
done

# Preserve memory for the identity flow on the constrained Docker runner.
# The checks above first prove normal init and required Sidekiq health. Stop
# optional background and observability workers only in this disposable
# container. Keep Sidekiq available until the temporary SSH key is propagated.
for component in alertmanager gitlab-exporter gitlab-kas node-exporter \
        postgres-exporter prometheus redis-exporter; do
    gitlab-ctl stop "$component" >/dev/null
done
# Scale the live Puma cluster without restarting the proven service.
puma_pid=$(</opt/gitlab/var/puma/puma.pid)
for _ in {1..4}; do
    kill -TTOU "$puma_pid"
    sleep 1
done
kill -0 "$puma_pid"

grep -Fxq 'VERSION_CODENAME=trixie' /etc/os-release
grep -Eq '^turnkey-gitlab-19\.1([.-]|$)' /etc/turnkey_version
test -d /usr/share/webmin/postfix
test -f /usr/lib/confconsole/plugins.d/Lets_Encrypt/get_certificate.py

# shellcheck disable=SC1090
. "$source_file"
: "${installed_version:?installed_version is missing from $source_file}"
: "${package_sha256:?package_sha256 is missing from $source_file}"
: "${repository_key_fingerprint:?repository_key_fingerprint is missing from $source_file}"
: "${repository_key_sha256:?repository_key_sha256 is missing from $source_file}"
test "$(dpkg-query -W -f='${Version}' gitlab-ce)" = "$installed_version"
test "$installed_version" = 19.6.2-ce.0
test "$package_sha256" = b5a6e55f2258954695589356eb959d77fd7b19d7c62c8656f5d99af7e71a74b1
test "$repository_key_sha256" = 003c0ca2fea61767f8c6de7a1c0f49fc88ea3c8db95e3cd1856b32ce9d876e0f
test "$(gpg --show-keys --with-colons /usr/share/keyrings/gitlab-ce.gpg |
    awk -F: '$1 == "fpr" { print $10; exit }')" = \
    "$repository_key_fingerprint"

authenticated=false
for _ in {1..30}; do
    if authenticate_root; then
        authenticated=true
        break
    fi
    sleep 2
done
$authenticated

mark_phase project-api
gitlab-rails runner \
    "item = User.find_by_username('root').personal_access_tokens.create!(scopes: ['api'], name: '$fixture', expires_at: 1.day.from_now); item.set_token('$token'); item.save!"

project=$("${curl_local[@]}" --fail --request POST \
    --header "PRIVATE-TOKEN: $token" \
    --data-urlencode "name=$fixture" \
    --data-urlencode "path=$fixture" \
    --data 'visibility=private' \
    "$base/api/v4/projects")
project_id=$(json_field id <<<"$project")
test "$(json_field path <<<"$project")" = "$fixture"

ssh-keygen -q -t ed25519 -N '' -f "$work/id"
key=$("${curl_local[@]}" --fail --request POST \
    --header "PRIVATE-TOKEN: $token" \
    --data-urlencode "title=$fixture" \
    --data-urlencode "key=$(<"$work/id.pub")" \
    "$base/api/v4/user/keys")
key_id=$(json_field id <<<"$key")
ssh-keyscan -T 10 127.0.0.1 >"$work/known_hosts" 2>/dev/null
export GIT_SSH_COMMAND="ssh -i $work/id -o IdentitiesOnly=yes -o UserKnownHostsFile=$work/known_hosts"

mark_phase ssh-git-round-trip
git -C "$work" init -q repository
git -C "$work/repository" config user.name 'TurnKey acceptance'
git -C "$work/repository" config user.email 'acceptance@example.invalid'
printf 'GitLab v19 project round trip\n' >"$work/repository/README.md"
git -C "$work/repository" add README.md
git -C "$work/repository" commit -qm 'Add acceptance marker'
git -C "$work/repository" remote add origin \
    "git@127.0.0.1:root/$fixture.git"
git -C "$work/repository" push -q -u origin HEAD:main
git clone -q "git@127.0.0.1:root/$fixture.git" "$work/readback"
grep -Fxq 'GitLab v19 project round trip' "$work/readback/README.md" ||
    fail 'cloned repository does not contain the pushed marker'

"${curl_local[@]}" --fail --location --cookie "$cookie" \
    "$base/root/$fixture/-/raw/main/README.md" |
    grep -Fxq 'GitLab v19 project round trip' ||
    fail 'authenticated web raw read does not contain the pushed marker'

mark_phase database-readback
gitlab-psql --no-align --tuples-only --command \
    "SELECT path FROM projects WHERE id = $project_id;" |
    grep -Fxq "$fixture"

mark_phase background-jobs
gitlab-ctl status sidekiq | grep -Fq 'run: sidekiq:' ||
    fail 'Sidekiq is not running before the job round trip'
ruby=$(mktemp /tmp/gitlab-v19-background-job.XXXXXXXX.rb)
cat >"$ruby" <<'RUBY'
require 'sidekiq/api'
project_id = Integer(ENV.fetch('TKL_PROJECT_ID'), 10)
statistics = ['repository_size']
lease_key = ['project_cache_worker', project_id, *statistics].join(':')
jid = ProjectCacheWorker.perform_async(project_id, [], statistics)
deadline = 90.seconds.from_now
loop do
  followup = Sidekiq::ScheduledSet.new.find do |job|
    job.klass == 'UpdateProjectStatisticsWorker' &&
      job.args[0] == lease_key && job.args[1] == project_id
  end
  if followup
    followup.delete
    puts "Sidekiq project cache round trip: #{jid}"
    break
  end
  retry_job = Sidekiq::RetrySet.new.find_job(jid)
  raise "ProjectCacheWorker entered retry: #{retry_job.error_message}" if retry_job
  raise 'ProjectCacheWorker timed out' if Time.current >= deadline
  sleep 1
end
RUBY
chgrp git "$ruby"
chmod 0640 "$ruby"
TKL_PROJECT_ID=$project_id gitlab-rails runner "$ruby"

mark_phase package-update-channel
gitlab-update --check >"$work/update"
candidate=$(sed -n 's/^candidate=//p' "$work/update")
status=$(sed -n 's/^status=//p' "$work/update")
test -n "$candidate"
grep -Fxq 'channel=official-gitlab-ce-debian-trixie' "$work/update" ||
    fail 'updater did not report the official GitLab CE Debian Trixie channel'
grep -Fxq "integrity=APT-signed-by-$repository_key_fingerprint" "$work/update" ||
    fail 'updater did not report the pinned repository key fingerprint'
grep -Fxq "repository_key_download_sha256=$repository_key_sha256" \
        "$work/update" ||
    fail 'updater did not report the verified repository key download hash'

mark_phase result
cat >"$result" <<EOF
package_source=Official GitLab CE Debian Trixie repository
installed_version=$installed_version
runtime_checks=normal init; root web login and firstboot email; project API create and web read; SSH Git push and clone; PostgreSQL readback; Sidekiq project cache job; Postfix
updater_command=gitlab-update --check
updater_result=$status; candidate=$candidate
updater_channel=official GitLab CE Debian Trixie, supervised required-stop upgrades
integrity_evidence=repository key $repository_key_fingerprint; repository key download SHA-256 $repository_key_sha256; package SHA-256 $package_sha256
EOF
mark_phase complete

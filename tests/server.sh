# Turn a fresh Ubuntu into a server for the tests: user jdoe, SSH on ports 22 and 2222,
# Docker, and a mail server that keeps the messages in /tmp/mail.txt.
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends docker.io openssh-server python3 curl procps ca-certificates >/dev/null
useradd --create-home --shell /bin/bash --groups docker jdoe
echo "jdoe:$1" | chpasswd
install -d -o jdoe -g jdoe /pool/jdoe "/pool/jdoe/my jobs" /pool/jdoe/calculix
mkdir -p /run/sshd
/usr/sbin/sshd -p 22 -p 2222 -o PasswordAuthentication=yes
docker info >/dev/null 2>&1 || service docker start
for i in $(seq 30); do docker info >/dev/null 2>&1 && break; sleep 1; done
docker info --format 'Docker {{.ServerVersion}} on {{.OperatingSystem}}, {{.Architecture}}'
setsid nohup python3 "$(dirname "$0")/mail_server.py" >/tmp/mail_server.log 2>&1 </dev/null &

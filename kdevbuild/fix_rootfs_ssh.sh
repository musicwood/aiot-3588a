#!/bin/bash
# 为各发行版 rootfs 开启 SSH 密码登录（root/admin）
#
# 用法（在 kdevbuild/*_image.sh 里，mount rootfs.img /mnt 之后调用）：
#     bash "$(cd "$(dirname "$0")" && pwd)/fix_rootfs_ssh.sh" /mnt || true
#
# 处理内容：
#   1. 写入 /etc/ssh/sshd_config.d/00-kdev-password-auth.conf
#      （数字前缀最早加载，OpenSSH 同名配置首项生效）
#   2. 在 /etc/ssh/sshd_config 顶部同步写入同一段配置
#   3. 注释掉 sshd_config.d 里已有的 PasswordAuthentication no /
#      PermitRootLogin no|prohibit-password 等冲突项
#   4. 存在 cloud-init 时写入 ssh_pwauth: true / disable_root: false
#   5. 确保 ssh.service / sshd.service（或 socket）开机自启
set -u

MNT="${1:-/mnt}"

if [ ! -d "$MNT" ]; then
    echo "[fix_ssh] 警告: 挂载点 $MNT 不存在，跳过"
    exit 0
fi

if [ ! -e "$MNT/usr/sbin/sshd" ] && [ ! -e "$MNT/etc/ssh/sshd_config" ]; then
    echo "[fix_ssh] 未检测到 OpenSSH sshd，跳过"
    exit 0
fi

if command -v python3 >/dev/null 2>&1; then
    python3 - "$MNT" <<'PYEOF'
import glob
import os
import sys

mnt = sys.argv[1].rstrip('/')
ssh_dir = os.path.join(mnt, 'etc/ssh')
main_cfg = os.path.join(ssh_dir, 'sshd_config')
drop_dir = os.path.join(ssh_dir, 'sshd_config.d')
our_drop = os.path.join(drop_dir, '00-kdev-password-auth.conf')

start = '# KDEV_SSH_PASSWORD_BEGIN'
end = '# KDEV_SSH_PASSWORD_END'
directives = [
    'PermitRootLogin yes',
    'PasswordAuthentication yes',
    'KbdInteractiveAuthentication yes',
    'PermitEmptyPasswords no',
    'PubkeyAuthentication yes',
    'UsePAM yes',
]
block = '\n'.join([start] + directives + [end]) + '\n'

conflict_keys = (
    'PermitRootLogin',
    'PasswordAuthentication',
    'KbdInteractiveAuthentication',
    'ChallengeResponseAuthentication',
    'PermitEmptyPasswords',
)


def is_conflict(line):
    stripped = line.lstrip()
    if not stripped or stripped.startswith('#'):
        return False
    for key in conflict_keys:
        if stripped.startswith(key):
            rest = stripped[len(key):]
            if rest == '' or rest[0] in ' \t=':
                return True
    return False


def strip_managed_block(text):
    out = []
    skipping = False
    for line in text.splitlines(True):
        if line.strip() == start:
            skipping = True
            continue
        if skipping:
            if line.strip() == end:
                skipping = False
            continue
        out.append(line)
    return ''.join(out)


# 1. 清理 sshd_config.d 里的冲突配置（云镜像常见 50-cloud-init.conf）
if os.path.isdir(drop_dir):
    for path in sorted(glob.glob(os.path.join(drop_dir, '*.conf'))):
        if os.path.abspath(path) == os.path.abspath(our_drop):
            continue
        try:
            with open(path, encoding='utf-8', errors='replace') as f:
                text = f.read()
        except OSError:
            continue
        changed = False
        new_lines = []
        for line in text.splitlines(True):
            if is_conflict(line):
                stripped = line.lstrip()
                indent = line[:len(line) - len(stripped)]
                if not line.endswith('\n'):
                    stripped += '\n'
                new_lines.append(indent + '# [kdev] disabled: ' + stripped)
                changed = True
            else:
                new_lines.append(line)
        if changed:
            with open(path, 'w', encoding='utf-8') as f:
                f.write(''.join(new_lines))
            print('[fix_ssh] 已禁用冲突配置: %s' % path.replace(mnt, ''))

# 2. 写入高优先级 drop-in
os.makedirs(drop_dir, exist_ok=True)
with open(our_drop, 'w', encoding='utf-8') as f:
    f.write(block)
try:
    os.chmod(our_drop, 0o644)
except OSError:
    pass
print('[fix_ssh] 已写入 /etc/ssh/sshd_config.d/00-kdev-password-auth.conf')

# 3. 主配置顶部写入同一段配置（兼容没有 Include 的发行版）
if os.path.isfile(main_cfg):
    with open(main_cfg, encoding='utf-8', errors='replace') as f:
        text = f.read()
    text = strip_managed_block(text)
    with open(main_cfg, 'w', encoding='utf-8') as f:
        f.write(block + text)
    print('[fix_ssh] 已更新 /etc/ssh/sshd_config')
else:
    print('[fix_ssh] 警告: /etc/ssh/sshd_config 不存在，跳过主配置')

# 4. cloud-init 首次启动时保持密码登录 / 允许 root
cloud_dir = os.path.join(mnt, 'etc/cloud')
if os.path.isdir(cloud_dir):
    os.makedirs(os.path.join(cloud_dir, 'cloud.cfg.d'), exist_ok=True)
    cloud_cfg = os.path.join(cloud_dir, 'cloud.cfg.d', '99-kdev-ssh.cfg')
    with open(cloud_cfg, 'w', encoding='utf-8') as f:
        f.write('ssh_pwauth: true\ndisable_root: false\n')
    try:
        os.chmod(cloud_cfg, 0o644)
    except OSError:
        pass
    print('[fix_ssh] 已写入 /etc/cloud/cloud.cfg.d/99-kdev-ssh.cfg')
PYEOF
else
    echo "[fix_ssh] 警告: 宿主机没有 python3，改用 sed 处理 sshd_config"
    mkdir -p "$MNT/etc/ssh/sshd_config.d" 2>/dev/null || true
    for f in "$MNT/etc/ssh/sshd_config.d"/*.conf; do
        [ -f "$f" ] || continue
        sed -i -E 's/^([[:space:]]*)(PermitRootLogin|PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication|PermitEmptyPasswords)([[:space:]=])/# [kdev] disabled: \1\2\3/' "$f" || true
    done
    cat > "$MNT/etc/ssh/sshd_config.d/00-kdev-password-auth.conf" <<'EOF'
# KDEV_SSH_PASSWORD_BEGIN
PermitRootLogin yes
PasswordAuthentication yes
KbdInteractiveAuthentication yes
PermitEmptyPasswords no
PubkeyAuthentication yes
UsePAM yes
# KDEV_SSH_PASSWORD_END
EOF
    if [ -f "$MNT/etc/ssh/sshd_config" ]; then
        sed -i '/^# KDEV_SSH_PASSWORD_BEGIN$/,/^# KDEV_SSH_PASSWORD_END$/d' "$MNT/etc/ssh/sshd_config" 2>/dev/null || true
        tmp="$MNT/etc/ssh/sshd_config.kdev"
        {
            cat "$MNT/etc/ssh/sshd_config.d/00-kdev-password-auth.conf"
            cat "$MNT/etc/ssh/sshd_config"
        } > "$tmp" && mv -f "$tmp" "$MNT/etc/ssh/sshd_config"
    fi
fi

# 5. 确保 sshd 开机自启
WANTS="$MNT/etc/systemd/system/multi-user.target.wants"
mkdir -p "$WANTS" 2>/dev/null || true
ENABLED=0
for unit in ssh.service sshd.service; do
    if [ -f "$MNT/lib/systemd/system/$unit" ] || [ -f "$MNT/usr/lib/systemd/system/$unit" ] || [ -f "$MNT/etc/systemd/system/$unit" ]; then
        if [ ! -e "$WANTS/$unit" ] && [ ! -L "$WANTS/$unit" ]; then
            ln -sf "../$unit" "$WANTS/$unit" 2>/dev/null || true
            echo "[fix_ssh] 已 enable $unit"
        else
            echo "[fix_ssh] $unit 已 enable"
        fi
        ENABLED=1
        break
    fi
done
if [ "$ENABLED" = "0" ] && { [ -f "$MNT/lib/systemd/system/ssh.socket" ] || [ -f "$MNT/usr/lib/systemd/system/ssh.socket" ]; }; then
    SOCKWANTS="$MNT/etc/systemd/system/sockets.target.wants"
    mkdir -p "$SOCKWANTS" 2>/dev/null || true
    if [ ! -e "$SOCKWANTS/ssh.socket" ] && [ ! -L "$SOCKWANTS/ssh.socket" ]; then
        ln -sf ../ssh.socket "$SOCKWANTS/ssh.socket" 2>/dev/null || true
        echo "[fix_ssh] 已 enable ssh.socket"
    fi
    ENABLED=1
fi
if [ "$ENABLED" = "0" ] && [ -d "$MNT/etc/rc2.d" ] && [ -f "$MNT/etc/init.d/ssh" ]; then
    ln -sf ../init.d/ssh "$MNT/etc/rc2.d/S01ssh" 2>/dev/null || true
    echo "[fix_ssh] 已 enable sysv ssh"
fi

exit 0

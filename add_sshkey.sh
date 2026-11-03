#!/usr/bin/env bash
# 用法: sudo bash enable-key-login.sh [目标用户，默认 root]
set -euo pipefail

TARGET_USER="${1:-root}"
[[ $EUID -eq 0 ]] || { echo "请用 root 或 sudo 运行"; exit 1; }
id "$TARGET_USER" &>/dev/null || { echo "用户 $TARGET_USER 不存在"; exit 1; }
command -v ssh-keygen >/dev/null || { echo "未找到 ssh-keygen"; exit 1; }

HOME_DIR=$(getent passwd "$TARGET_USER" | cut -d: -f6)
TS=$(date +%Y%m%d%H%M%S)
BACKUP_DIR="/root/sshd_backup_$TS"
TMP=$(mktemp -d)
trap 'shred -u "$TMP"/id_ed25519 2>/dev/null || true; rm -rf "$TMP"' EXIT

# 1. 生成密钥对（临时目录，无口令）
ssh-keygen -t ed25519 -N "" -C "${TARGET_USER}@$(hostname)-$TS" -f "$TMP/id_ed25519" -q

# 2. 安装公钥
install -d -m 700 -o "$TARGET_USER" -g "$(id -gn "$TARGET_USER")" "$HOME_DIR/.ssh"
AK="$HOME_DIR/.ssh/authorized_keys"
touch "$AK"
cat "$TMP/id_ed25519.pub" >> "$AK"
chown "$TARGET_USER:$(id -gn "$TARGET_USER")" "$AK"
chmod 600 "$AK"

# 3. 只显示这一次私钥
echo
echo "=================== 私钥（仅显示这一次，请立即保存）==================="
cat "$TMP/id_ed25519"
echo "======================================================================="
echo "保存为本地文件后执行: chmod 600 <文件> && ssh -i <文件> ${TARGET_USER}@<服务器IP>"
echo
read -r -p "确认已保存私钥？输入 yes 继续关闭密码登录: " ans
if [[ "$ans" != "yes" ]]; then
  echo "已取消，sshd 配置未改动（公钥已写入 $AK）。"
  exit 1
fi

# 4. 备份并修改 sshd 配置
mkdir -p "$BACKUP_DIR"
cp -a /etc/ssh/sshd_config "$BACKUP_DIR/"
[[ -d /etc/ssh/sshd_config.d ]] && cp -a /etc/ssh/sshd_config.d "$BACKUP_DIR/"

# 注释掉所有已有的相关指令（避免被 cloud-init 等 drop-in 覆盖）
FILES=(/etc/ssh/sshd_config)
[[ -d /etc/ssh/sshd_config.d ]] && FILES+=(/etc/ssh/sshd_config.d/*.conf)
for f in "${FILES[@]}"; do
  [[ -f "$f" ]] || continue
  sed -i -E 's/^([[:space:]]*)(PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication|PubkeyAuthentication)\b/#\1\2/I' "$f"
done

CONF=$'PubkeyAuthentication yes\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nChallengeResponseAuthentication no\n'
if grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config; then
  mkdir -p /etc/ssh/sshd_config.d
  printf '%s' "$CONF" > /etc/ssh/sshd_config.d/00-keyonly.conf
else
  # 没有 Include 时插到文件开头，避免落入 Match 块
  printf '%s\n' "$CONF" | cat - /etc/ssh/sshd_config > "$TMP/sshd_new"
  cat "$TMP/sshd_new" > /etc/ssh/sshd_config
fi

# 5. 校验，失败则回滚
mkdir -p /run/sshd
if ! sshd -t; then
  echo "sshd 配置校验失败，正在回滚..."
  cp -a "$BACKUP_DIR/sshd_config" /etc/ssh/sshd_config
  rm -f /etc/ssh/sshd_config.d/00-keyonly.conf
  [[ -d "$BACKUP_DIR/sshd_config.d" ]] && cp -a "$BACKUP_DIR/sshd_config.d/." /etc/ssh/sshd_config.d/
  exit 1
fi

# 6. 重载 sshd（不会断开现有连接）
if systemctl list-unit-files | grep -q '^ssh\.service'; then
  systemctl reload ssh
else
  systemctl reload sshd
fi

# 7. 验证生效
echo
sshd -T | grep -Ei '^(passwordauthentication|pubkeyauthentication|kbdinteractiveauthentication)'
echo
echo "完成。配置备份: $BACKUP_DIR"
echo "【重要】先不要关闭当前会话，另开终端用私钥测试能否登录。"

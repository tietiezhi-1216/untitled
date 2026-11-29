#!/bin/bash
# The user explicitly opens this command and authenticates in their own Terminal.
set -euo pipefail
resource_dir="$(cd "$(dirname "$0")/../PeripheralAudio" && pwd)"
echo "安装 Untitled Microphone 供听写、会议或录音应用选择。"
echo "macOS 会要求管理员密码。安装后请在方便时重启 Mac。"
exec /usr/bin/sudo /bin/bash "$resource_dir/install.sh" install

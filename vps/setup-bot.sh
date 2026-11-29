#!/usr/bin/env bash
# Telegram bot + autodeploy + Git Relay setup for Ubuntu VPS.
# Run: curl -fsSL <raw-url> | bash   (secrets are asked interactively, never stored in this file)
set -euo pipefail
read -rp "GitHub username: " GH_USER </dev/tty
read -rp "Назва репозиторію [my-bot]: " REPO </dev/tty; REPO=${REPO:-my-bot}
read -rsp "Telegram bot token: " TG_TOKEN </dev/tty; echo
read -rsp "Anthropic API key: " ANTHROPIC_KEY </dev/tty; echo
read -rsp "GitHub token: " GH_TOKEN </dev/tty; echo
read -rp "Твій Telegram ID (Enter = бот відкритий для всіх): " ALLOWED_IDS </dev/tty
export DEBIAN_FRONTEND=noninteractive
echo "==> Встановлюю пакети..."
apt-get update -y -qq && apt-get install -y -qq git python3 python3-pip python3-venv curl >/dev/null
git config --global credential.helper store
git config --global user.name auto-deploy
git config --global user.email deploy@server
umask 077; printf 'https://%s:%s@github.com\n' "$GH_USER" "$GH_TOKEN" > /root/.git-credentials; umask 022
D=/root/$REPO
echo "==> Клоную $GH_USER/$REPO..."
[ -d "$D/.git" ] || git clone "https://github.com/$GH_USER/$REPO.git" "$D"
cd "$D"
umask 077
cat > .env <<EOF
TELEGRAM_TOKEN=$TG_TOKEN
ANTHROPIC_API_KEY=$ANTHROPIC_KEY
GITHUB_TOKEN=$GH_TOKEN
GITHUB_REPO=$GH_USER/$REPO
ALLOWED_IDS=$ALLOWED_IDS
CLAUDE_MODEL=claude-opus-5-5
EOF
umask 022
printf 'anthropic>=0.40.0\npython-telegram-bot>=21.0\npython-dotenv>=1.0.0\n' > requirements.txt
printf '.env\nvenv/\n__pycache__/\n*.pyc\n' > .gitignore
[ -f CLAUDE.md ] || cat > CLAUDE.md <<'MD'
# Telegram bot
Telegram-бот на Python (python-telegram-bot v21 + Anthropic API). Код: bot.py.
Сервер робить git pull з main щохвилини й перезапускає бота (mybot.service).
Секрети лише в .env на сервері, ніколи не комітити.
Git Relay: запиши {"id":"унікальний-id","cmd":"команда"} у cmds/pending.json,
результат зʼявиться в cmds/result.json приблизно за 5 секунд (виконується від root).
MD
[ -f bot.py ] || cat > bot.py <<'PY'
import os, logging
from collections import defaultdict, deque
from dotenv import load_dotenv
from anthropic import AsyncAnthropic
from telegram import Update
from telegram.ext import Application, CommandHandler, MessageHandler, ContextTypes, filters

load_dotenv()
logging.basicConfig(level=logging.INFO)
client = AsyncAnthropic(api_key=os.environ["ANTHROPIC_API_KEY"])
MODEL = os.getenv("CLAUDE_MODEL", "claude-opus-5-5")
ALLOWED = {int(x) for x in os.getenv("ALLOWED_IDS", "").replace(" ", "").split(",") if x}
SYSTEM = "Ти корисний асистент. Відповідай мовою користувача."
history = defaultdict(lambda: deque(maxlen=20))

async def start(update: Update, ctx: ContextTypes.DEFAULT_TYPE):
    await update.message.reply_text(f"Привіт! Твій Telegram ID: {update.effective_user.id}")

async def reset(update: Update, ctx: ContextTypes.DEFAULT_TYPE):
    history[update.effective_user.id].clear()
    await update.message.reply_text("Історію очищено.")

async def chat(update: Update, ctx: ContextTypes.DEFAULT_TYPE):
    uid = update.effective_user.id
    if ALLOWED and uid not in ALLOWED:
        await update.message.reply_text("Доступ закрито.")
        return
    h = history[uid]
    h.append({"role": "user", "content": update.message.text})
    try:
        r = await client.messages.create(model=MODEL, max_tokens=2000, system=SYSTEM, messages=list(h))
        text = "".join(b.text for b in r.content if b.type == "text") or "(порожня відповідь)"
    except Exception as e:
        h.pop()
        logging.exception("API error")
        await update.message.reply_text(f"Помилка: {e}")
        return
    h.append({"role": "assistant", "content": text})
    for i in range(0, len(text), 4000):
        await update.message.reply_text(text[i:i + 4000])

def main():
    app = Application.builder().token(os.environ["TELEGRAM_TOKEN"]).build()
    app.add_handler(CommandHandler("start", start))
    app.add_handler(CommandHandler("reset", reset))
    app.add_handler(MessageHandler(filters.TEXT & ~filters.COMMAND, chat))
    app.run_polling()

if __name__ == "__main__":
    main()
PY
cat > cmd_runner.py <<'PY'
import base64, json, os, subprocess, time, urllib.request, urllib.error
TOKEN = os.environ["GITHUB_TOKEN"]
REPO = os.environ["GITHUB_REPO"]
BRANCH = os.getenv("GITHUB_BRANCH", "main")
API = f"https://api.github.com/repos/{REPO}/contents/cmds/"
H = {"Authorization": f"Bearer {TOKEN}", "Accept": "application/vnd.github+json", "User-Agent": "cmd-runner"}

def req(method, url, data=None):
    body = json.dumps(data).encode() if data else None
    with urllib.request.urlopen(urllib.request.Request(url, data=body, headers=H, method=method), timeout=30) as f:
        return json.load(f)

def get(name):
    try:
        j = req("GET", f"{API}{name}?ref={BRANCH}")
        return json.loads(base64.b64decode(j["content"]) or "{}"), j["sha"]
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return {}, None
        raise

def put(name, obj, sha, msg):
    d = {"message": msg, "branch": BRANCH,
         "content": base64.b64encode(json.dumps(obj, ensure_ascii=False, indent=2).encode()).decode()}
    if sha:
        d["sha"] = sha
    req("PUT", API + name, d)

while True:
    try:
        p, _ = get("pending.json")
        cid, cmd = p.get("id"), p.get("cmd")
        if cid and cmd:
            r, rsha = get("result.json")
            if r.get("id") != cid:
                try:
                    o = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=120, cwd="/root")
                    res = {"id": cid, "cmd": cmd, "exit": o.returncode,
                           "stdout": o.stdout[-3000:], "stderr": o.stderr[-3000:]}
                except subprocess.TimeoutExpired:
                    res = {"id": cid, "cmd": cmd, "exit": None, "error": "timeout 120s"}
                res["ts"] = time.strftime("%Y-%m-%d %H:%M:%S")
                put("result.json", res, rsha, f"relay result {cid}")
    except Exception as e:
        print("error:", e, flush=True)
    time.sleep(5)
PY
mkdir -p cmds
[ -f cmds/pending.json ] || echo '{}' > cmds/pending.json
[ -f cmds/result.json ] || echo '{}' > cmds/result.json
cat > cmdrunner.service <<EOF
[Unit]
Description=Git Relay command runner
After=network-online.target
Wants=network-online.target
[Service]
User=root
WorkingDirectory=$D
EnvironmentFile=-$D/.env
ExecStart=/usr/bin/python3 $D/cmd_runner.py
Restart=always
RestartSec=10
[Install]
WantedBy=multi-user.target
EOF
echo "==> Створюю Python-середовище (1-2 хв)..."
python3 -m venv venv
venv/bin/pip install -q --upgrade pip
venv/bin/pip install -q -r requirements.txt
echo "==> Пушу файли на GitHub..."
git add bot.py requirements.txt .gitignore CLAUDE.md cmd_runner.py cmdrunner.service cmds
git commit -qm "Bot, autodeploy and Git Relay setup" || true
git branch -M main
git push -u origin main
echo "==> Налаштовую сервіси..."
cat > /etc/systemd/system/mybot.service <<EOF
[Unit]
Description=Telegram bot
After=network-online.target
Wants=network-online.target
[Service]
WorkingDirectory=$D
ExecStart=$D/venv/bin/python bot.py
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF
{ echo '#!/bin/bash'; echo "cd $D || exit 1"; cat <<'SH'
OLD=$(git rev-parse HEAD)
git pull -q --ff-only || exit 0
NEW=$(git rev-parse HEAD)
[ "$OLD" = "$NEW" ] && exit 0
CHANGED=$(git diff --name-only "$OLD" "$NEW")
echo "$CHANGED" | grep -qv '^cmds/' || exit 0
venv/bin/pip install -q -r requirements.txt
systemctl restart mybot
if echo "$CHANGED" | grep -qE '^cmd_runner.py$|^cmdrunner.service$'; then
  cp cmdrunner.service /etc/systemd/system/ && systemctl daemon-reload && systemctl restart cmdrunner
fi
SH
} > /root/autodeploy.sh
chmod +x /root/autodeploy.sh
cat > /etc/systemd/system/autodeploy.service <<'EOF'
[Unit]
Description=Pull repo and restart bot
[Service]
Type=oneshot
ExecStart=/root/autodeploy.sh
EOF
cat > /etc/systemd/system/autodeploy.timer <<'EOF'
[Unit]
Description=Run autodeploy every minute
[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
[Install]
WantedBy=timers.target
EOF
cp cmdrunner.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now mybot autodeploy.timer cmdrunner
systemctl restart mybot cmdrunner
sleep 5
echo "==> Статус:"
systemctl is-active mybot cmdrunner autodeploy.timer || true
journalctl -u mybot -n 8 --no-pager | sed -E 's/bot[0-9]+:[A-Za-z0-9_-]+/bot<TOKEN>/g' || true
echo "✅ Готово. Надішли боту /start у Telegram."

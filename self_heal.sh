#!/bin/bash
# 每日 15:50 自动运行（crontab: 50 15 * * 1-5）
# 两层自愈：
#   - THS数据缺失 → 本地重跑爬虫（国内IP，EM+THS都能抓）
#   - 记录策略权重进化日志

REPO_DIR="/Users/admin/.assistant/fund_flow_github"
GITHUB_DB="$REPO_DIR/fund_flow.db"
LOG="$REPO_DIR/self_heal.log"
PYTHON="/Library/Developer/CommandLineTools/usr/bin/python3"
DATE=$(TZ='Asia/Shanghai' date '+%Y-%m-%d')
TS=$(TZ='Asia/Shanghai' date '+%Y-%m-%d %H:%M:%S')

# ── 清除可能被 launchd 注入的脏代理环境变量 ──
# Why: 2026-10-30 和 2026-11-02 连续两次 self_heal 跑 scraper 时
#      curl_cffi/akshare 全报 Connection closed，但 curl 直测数据源是通的，
#      定位为 launchd 注入的 HTTP_PROXY 等变量指向已失效代理端口
# How to apply: 任何从 crontab 启动的脚本都加这段，scraper.py 启动前确保环境干净
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy NO_PROXY no_proxy

# ── 交易日判断：非交易日直接退出 ──
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/Library/Developer/CommandLineTools/usr/bin:$PATH"
$PYTHON "$REPO_DIR/is_trade_day.py" "$DATE" > /dev/null 2>&1
if [ $? -eq 1 ]; then
    echo "[$TS] $DATE 非交易日，跳过自愈" >> "$LOG"
    exit 0
fi

# ── git push 辅助函数（crontab 非交互模式从 keychain 取 token）──
git_push() {
    local token
    token=$(security find-internet-password -s github.com -w 2>/dev/null)
    if [ -n "$token" ]; then
        git push "https://chenfei0710-source:${token}@github.com/chenfei0710-source/astock-fund-flow.git" main >> "$LOG" 2>&1
    else
        git_push
    fi
}

# 时间窗：只在 17:00-23:00 之间才允许补抓自愈（避免上午抢跑撞网络抖动）
HOUR=$(TZ='Asia/Shanghai' date '+%H')
if [ "$HOUR" -lt 17 ] || [ "$HOUR" -ge 23 ]; then
    echo "[$TS] ⏸️  非补抓时间窗（当前 $HOUR 时，仅 17-23 时允许），仅做完整性检查" >> "$LOG"
    # 仍然生成复盘报告，但不重跑 scraper
    cd "$REPO_DIR" || exit 1
    SKIP_HEAL=1
else
    SKIP_HEAL=0
fi

echo "[$TS] ===== 自检开始 DATE=$DATE =====" >> "$LOG"

cd "$REPO_DIR" || exit 1

# 1. 拉取最新远端状态（先中止可能卡住的 rebase，避免 detached HEAD）
echo "[$TS] git pull..." >> "$LOG"
git rebase --abort 2>/dev/null  # 安全清理：如果上次 rebase 卡住，先中止
git checkout main 2>/dev/null   # 确保在 main 分支上
token=$(security find-internet-password -s github.com -W 2>/dev/null)
if [ -n "$token" ]; then
    git pull --ff-only "https://chenfei0710-source:${token}@github.com/chenfei0710-source/astock-fund-flow.git" main >> "$LOG" 2>&1 || git pull --no-rebase "https://chenfei0710-source:${token}@github.com/chenfei0710-source/astock-fund-flow.git" main >> "$LOG" 2>&1
else
    git pull --ff-only origin main >> "$LOG" 2>&1 || git pull --no-rebase origin main >> "$LOG" 2>&1
fi

# 2. 检查关键数据表完整性
THS_COUNT=$($PYTHON -c "
import sqlite3
conn = sqlite3.connect('$GITHUB_DB')
n = conn.execute('SELECT COUNT(*) FROM sector_flow_ths WHERE date=?', ('$DATE',)).fetchone()[0]
conn.close()
print(n)
" 2>/dev/null)

RECO_COUNT=$($PYTHON -c "
import sqlite3
conn = sqlite3.connect('$GITHUB_DB')
n = conn.execute('SELECT COUNT(*) FROM stock_reco WHERE date=?', ('$DATE',)).fetchone()[0]
conn.close()
print(n)
" 2>/dev/null)

MF_COUNT=$($PYTHON -c "
import sqlite3
conn = sqlite3.connect('$GITHUB_DB')
n = conn.execute('SELECT COUNT(*) FROM market_flow WHERE date=?', ('$DATE',)).fetchone()[0]
conn.close()
print(n)
" 2>/dev/null)

echo "[$TS] sector_flow_ths[$DATE]=$THS_COUNT 条，stock_reco=$RECO_COUNT 条，market_flow=$MF_COUNT 条" >> "$LOG"

# 3. 数据缺失时：本地重跑爬虫（国内IP，EM+THS都能抓）
# 完整性检查：THS 板块、market_flow、stock_reco 任一为空都触发自愈
NEED_HEAL=0
[ "$THS_COUNT" = "0" ] || [ -z "$THS_COUNT" ] && NEED_HEAL=1
[ "$MF_COUNT" = "0" ] || [ -z "$MF_COUNT" ] && NEED_HEAL=1
[ "$RECO_COUNT" = "0" ] || [ -z "$RECO_COUNT" ] && NEED_HEAL=1

if [ "$NEED_HEAL" = "1" ] && [ "$SKIP_HEAL" = "1" ]; then
    echo "[$TS] ⚠️  数据缺失（THS=$THS_COUNT MF=$MF_COUNT RECO=$RECO_COUNT）但非补抓时间窗，跳过自愈（17时后再补）" >> "$LOG"
elif [ "$NEED_HEAL" = "1" ]; then
    echo "[$TS] ⚠️  数据缺失（THS=$THS_COUNT MF=$MF_COUNT RECO=$RECO_COUNT），触发本地自愈..." >> "$LOG"

    # 本地环境补全依赖
    $PYTHON -m pip install --quiet curl_cffi py-mini-racer requests akshare yfinance >> "$LOG" 2>&1

    # 重跑爬虫（本地在国内，THS+EM都能抓）
    $PYTHON "$REPO_DIR/scraper.py" >> "$LOG" 2>&1
    SCRAPER_EXIT=$?

    if [ $SCRAPER_EXIT -eq 0 ]; then
        # 验证结果
        THS_AFTER=$($PYTHON -c "
import sqlite3
conn = sqlite3.connect('$GITHUB_DB')
n = conn.execute('SELECT COUNT(*) FROM sector_flow_ths WHERE date=?', ('$DATE',)).fetchone()[0]
conn.close()
print(n)
" 2>/dev/null)
        MF_AFTER=$($PYTHON -c "
import sqlite3
conn = sqlite3.connect('$GITHUB_DB')
n = conn.execute('SELECT COUNT(*) FROM market_flow WHERE date=?', ('$DATE',)).fetchone()[0]
conn.close()
print(n)
" 2>/dev/null)
        echo "[$TS] 自愈后 THS=$THS_AFTER 条，market_flow=$MF_AFTER 条" >> "$LOG"

        if [ "$THS_AFTER" != "0" ]; then
            # 导出 JSON 并推送
            $PYTHON "$REPO_DIR/export_json.py" >> "$LOG" 2>&1
            git add data/ fund_flow.db >> "$LOG" 2>&1
            git diff --cached --quiet || git commit -m "本地自愈: 补全 $DATE 数据（本机重跑）" >> "$LOG" 2>&1
            git_push
            echo "[$TS] ✅ 本地自愈成功并推送" >> "$LOG"
        else
            echo "[$TS] ❌ 本地自愈后数据仍为空，可能今日非交易日" >> "$LOG"
        fi
    else
        echo "[$TS] ❌ 爬虫退出码=$SCRAPER_EXIT，检查上方日志" >> "$LOG"
    fi
else
    echo "[$TS] ✅ 数据完整，无需干预" >> "$LOG"
fi

# 5. 生成当日复盘报告（基于9/18 CSS框架 + 当日真实数据）
echo "[$TS] 生成复盘报告..." >> "$LOG"
$PYTHON "$REPO_DIR/gen_review.py" "$DATE" >> "$LOG" 2>&1
if [ $? -eq 0 ]; then
    REPORT_FILE="review/$DATE/review_$DATE.html"
    if [ -f "$REPORT_FILE" ]; then
        FILE_SIZE=$(wc -c < "$REPORT_FILE")
        # 数据自检：对照数据库逐项校验 HTML 数值
        VERIFY_OUT=$($PYTHON "$REPO_DIR/verify_report.py" "$DATE" 2>&1)
        VERIFY_EXIT=$?
        echo "$VERIFY_OUT" >> "$LOG"
        if [ $VERIFY_EXIT -eq 0 ]; then
            echo "[$TS] ✅ 数据自检通过 ($FILE_SIZE bytes)" >> "$LOG"
            git add review/ data/ fund_flow.db >> "$LOG" 2>&1
            git diff --cached --quiet || git commit -m "复盘报告: $DATE" >> "$LOG" 2>&1
            git_push
            echo "[$TS] ✅ 复盘报告已生成并推送" >> "$LOG"
        else
            echo "[$TS] ❌ 数据自检失败：HTML 数值与数据库不一致，不推送" >> "$LOG"
            echo "[$TS] 需人工检查 verify_report.py 输出后再决定是否 push" >> "$LOG"
            # 飞书告警
            FEISHU_CONFIG="$REPO_DIR/.feishu.env"
            if [ -f "$FEISHU_CONFIG" ]; then
                source "$FEISHU_CONFIG"
                ALERT_CONTENT="⚠️ A股复盘数据自检失败 · $DATE
verify_report.py 发现 HTML 数值与数据库不一致，已阻止 push。

$(echo "$VERIFY_OUT" | tail -20)

请登录本机查看 self_heal.log 和 verify_report.py 输出"
                curl -s -X POST "https://open.feishu.cn/open-apis/auth/v3/tenant_access_token/internal" \
                    -H "Content-Type: application/json" \
                    -d "{\"app_id\":\"$FEISHU_APP_ID\",\"app_secret\":\"$FEISHU_APP_SECRET\"}" \
                    | $PYTHON -c "import sys,json; print(json.load(sys.stdin).get('tenant_access_token',''))" 2>/dev/null > /tmp/feishu_token
                FT=$(cat /tmp/feishu_token)
                if [ -n "$FT" ] && [ -n "$FEISHU_OPEN_ID" ]; then
                    $PYTHON -c "
import json
card = {'schema':'2.0','header':{'title':{'tag':'plain_text','content':'⚠️ 数据自检告警 · $DATE'},'template':'red'},'body':{'elements':[{'tag':'div','text':{'tag':'lark_md','content':'''$ALERT_CONTENT'''}}]}}
print(json.dumps(card))
" 2>/dev/null > /tmp/feishu_card
                    curl -s -X POST "https://open.feishu.cn/open-apis/im/v1/messages?receive_id_type=open_id" \
                        -H "Authorization: Bearer $FT" \
                        -H "Content-Type: application/json" \
                        -d "{\"receive_id\":\"$FEISHU_OPEN_ID\",\"msg_type\":\"interactive\",\"content\":$(cat /tmp/feishu_card | $PYTHON -c "import sys,json; print(json.dumps(json.load(sys.stdin)))")}" \
                        > /dev/null 2>&1
                    echo "[$TS] 飞书告警已发送" >> "$LOG"
                fi
            fi
        fi
    else
        echo "[$TS] ❌ 报告文件未生成: $REPORT_FILE" >> "$LOG"
    fi
else
    echo "[$TS] ⚠️ 复盘报告生成失败，检查 gen_review.py" >> "$LOG"
fi

# 4. 记录当前权重版本（自我进化日志）
$PYTHON - << PYEOF >> "$LOG" 2>&1
import sqlite3, json
conn = sqlite3.connect("$GITHUB_DB")
row = conn.execute("SELECT updated_date, sample_days, weights_json FROM strategy_weights ORDER BY updated_date DESC LIMIT 1").fetchone()
conn.close()
if row:
    w = json.loads(row[2])
    print(f"策略权重: {row[0]}（基于{row[1]}天）MACD金叉={w.get('macd_golden')} MA排列={w.get('ma_align')} 0轴={w.get('macd_zero')} 回调={w.get('pullback_10d')}")
else:
    print("权重: 使用默认基准（数据积累中）")
PYEOF

echo "[$TS] ===== 自检完成 =====" >> "$LOG"
echo "" >> "$LOG"

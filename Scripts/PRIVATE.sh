#!/bin/bash
# v5：koolproxy 规则净化 + 全新证书（修复段错误/过期）+ AdMask + AdGuardHome

# ================= 1. iKoolProxy =================
UPDATE_PACKAGE "ikoolproxy" "ilxp/luci-app-ikoolproxy" "main" "" "koolproxy"

IKP_DIR="./package/luci-app-ikoolproxy"
KP_DIR="$IKP_DIR/root/usr/share/koolproxy"
DATA_DIR="$KP_DIR/data"
RULE_DIR="$DATA_DIR/rules"
INIT="$IKP_DIR/root/etc/init.d/koolproxy"
CFG="$IKP_DIR/root/etc/config/koolproxy"

if [ -d "$IKP_DIR" ]; then
    sed -i 's/+@BUSYBOX_CONFIG_DIFF/+diffutils/g; s/++diffutils/+diffutils/g' "$IKP_DIR/Makefile"

    # ---- 预置规则（kp.dat 是加密规则包，3.8.5 加载失败且净化会破坏它，直接不要）----
    mkdir -p "$RULE_DIR"
    rm -f "$RULE_DIR/kp.dat"
    for RULE in koolproxy.txt daily.txt yhosts.txt adg.txt steven.txt antiad.txt adgk.txt; do
        if curl -fsSL --retry 3 -o "$RULE_DIR/$RULE" "https://cdn.jsdelivr.net/gh/ilxp/koolproxy@main/rules/$RULE"; then
            echo "rule $RULE: $(wc -c < "$RULE_DIR/$RULE") bytes"
        else
            echo "rule download FAILED: $RULE"; rm -f "$RULE_DIR/$RULE"
        fi
    done
    curl -fsSL --retry 3 -o "$KP_DIR/dnsmasq.adblock" "https://cdn.jsdelivr.net/gh/ilxp/koolproxy@main/rules/dnsmasq.adblock" || true
    find "$RULE_DIR" -type f -size 0 -delete

    # ---- 关键修复：剔除含逗号的新版 ABP 语法行 ----
    # 3.8.5 解析器遇到 "," 直接段错误（rc=139），整行丢弃，实测丢失约 20% 规则但可正常加载
    for RULE in koolproxy.txt daily.txt yhosts.txt adg.txt steven.txt antiad.txt adgk.txt; do
        [ -f "$RULE_DIR/$RULE" ] || continue
        cp -f "$RULE_DIR/$RULE" "$RULE_DIR/$RULE.raw"
        grep -v ',' "$RULE_DIR/$RULE.raw" > "$RULE_DIR/$RULE" 2>/dev/null || cp -f "$RULE_DIR/$RULE.raw" "$RULE_DIR/$RULE"
        rm -f "$RULE_DIR/$RULE.raw"
        echo "sanitize $RULE done: $(wc -l < "$RULE_DIR/$RULE") lines"
    done

    # ---- 规则更新防复发：kpupdate 下载后立即净化，否则新规则又带逗号把服务打死 ----
    if [ -f "$KP_DIR/kpupdate" ]; then
        mv -f "$KP_DIR/kpupdate" "$KP_DIR/kpupdate.orig"
        cat > "$KP_DIR/kpupdate" <<-'KPUP'
#!/bin/sh
D=/usr/share/koolproxy/data/rules
/usr/share/koolproxy/kpupdate.orig "$@"
rm -f "$D/kp.dat"
for f in koolproxy.txt daily.txt yhosts.txt adg.txt steven.txt antiad.txt adgk.txt; do
	[ -f "$D/$f" ] || continue
	cp -f "$D/$f" "$D/$f.tmp"
	grep -v ',' "$D/$f.tmp" > "$D/$f" 2>/dev/null || cp -f "$D/$f.tmp" "$D/$f"
	rm -f "$D/$f.tmp"
done
/etc/init.d/koolproxy restart >/dev/null 2>&1
KPUP
        chmod +x "$KP_DIR/kpupdate"
    fi

    # ---- 全新证书：删掉旧的一律重签（gen_ca.sh 里 -days 7300，20 年）----
    rm -rf "$DATA_DIR/certs" "$DATA_DIR/private" "$DATA_DIR/serial"
    if [ -f "$DATA_DIR/gen_ca.sh" ]; then
        ( cd "$DATA_DIR" && sh ./gen_ca.sh ) || echo "gen_ca failed"
    fi
    if [ -f "$DATA_DIR/certs/ca.crt" ]; then
        openssl x509 -in "$DATA_DIR/certs/ca.crt" -noout -dates -subject | sed 's/^/CA: /'
    else
        echo "WARN: CA cert not generated"
    fi

    # ---- 其余启动修复（沿用 v3/v4）----
    sed -i 's#^\([[:space:]]*\)iptables -t nat -C PREROUTING -p tcp -j KOOLPROXY.*#\1flush_nat#' "$INIT"
    sed -i 's|\$KP_DIR/data/cert/ca.crt|$KP_DIR/data/certs/ca.crt|g' "$INIT"
    sed -i 's#^\([[:space:]]*\)procd_set_param respawn$#\1procd_set_param respawn 3600 5 0#' "$INIT"

    if [ ! -s "$KP_DIR/koolproxy_ipset.conf" ]; then
        printf '%s\n' \
            'ipset=/doubleclick.net/black_koolproxy' \
            'ipset=/googlesyndication.com/black_koolproxy' \
            'ipset=/googleadservices.com/black_koolproxy' \
            'ipset=/googletagmanager.com/black_koolproxy' \
            'ipset=/google-analytics.com/black_koolproxy' \
            'ipset=/adservice.google.com/black_koolproxy' \
            'ipset=/cpmstar.com/black_koolproxy' \
            'ipset=/cpro.baidu.com/black_koolproxy' \
            'ipset=/pos.baidu.com/black_koolproxy' \
            'ipset=/hm.baidu.com/black_koolproxy' \
            'ipset=/tanx.com/black_koolproxy' \
            'ipset=/alimama.com/black_koolproxy' \
            'ipset=/mmstat.com/black_koolproxy' \
            'ipset=/gdt.qq.com/black_koolproxy' \
            'ipset=/e.qq.com/black_koolproxy' \
            'ipset=/pingjs.qq.com/black_koolproxy' \
            > "$KP_DIR/koolproxy_ipset.conf"
    fi

    cat > "$IKP_DIR/root/etc/init.d/kpdata" <<-'EOS'
#!/bin/sh /etc/rc.common
START=98
STOP=01

start() {
    if [ ! -d /etc/koolproxy_data/certs ]; then
        mkdir -p /etc/koolproxy_data
        cp -a /usr/share/koolproxy/data/. /etc/koolproxy_data/ 2>/dev/null
    fi
    grep -q " /usr/share/koolproxy/data " /proc/mounts || \
        mount --bind /etc/koolproxy_data /usr/share/koolproxy/data
}
EOS
    chmod +x "$IKP_DIR/root/etc/init.d/kpdata"
    mkdir -p "$IKP_DIR/root/etc/rc.d"
    ln -sf ../init.d/kpdata "$IKP_DIR/root/etc/rc.d/S98kpdata"

    # ---- 守护循环：清残留进程 + 等端口释放 + 崩溃日志落盘 ----
    cat > "$KP_DIR/kpguard.sh" <<-'EOS'
#!/bin/sh
B=/usr/share/koolproxy/koolproxy
L=/etc/koolproxy_crash.log
G=/etc/koolproxy.log
ulimit -n 32768 2>/dev/null
ulimit -c 0 2>/dev/null
while true; do
	if [ -f "$L" ] && [ "$(wc -l < "$L")" -gt 400 ]; then
		tail -n 200 "$L" > "$L.t" && mv "$L.t" "$L"
	fi
	if [ -f "$G" ] && [ "$(wc -l < "$G")" -gt 2000 ]; then
		tail -n 800 "$G" > "$G.t" && mv "$G.t" "$G"
	fi
	killall -q koolproxy 2>/dev/null
	n=0
	while grep -q ':0BB8 ' /proc/net/tcp 2>/dev/null; do
		n=$((n+1)); [ "$n" -ge 8 ] && break; sleep 1
	done
	s=$(date +%s)
	echo "$(date '+%F %T') start avail=$(awk '/MemAvailable/{print $2}' /proc/meminfo)k" >> "$L"
	"$B" --mark --ttl 160 -l 3 >> "$G" 2>&1
	rc=$?
	u=$(( $(date +%s) - s ))
	echo "$(date '+%F %T') EXIT rc=$rc up=${u}s" >> "$L"
	if [ "$u" -lt 20 ]; then sleep 10; else sleep 2; fi
done
EOS
    chmod +x "$KP_DIR/kpguard.sh"
    sed -i 's#^\([[:space:]]*\)procd_set_param command /usr/share/koolproxy/koolproxy$#\1procd_set_param command /usr/share/koolproxy/kpguard.sh#' "$INIT"

    sed -i '/^[[:space:]]*procd_set_param stdout 1[[:space:]]*$/d; /^[[:space:]]*procd_set_param stderr 1[[:space:]]*$/d' "$INIT"
    sed -i '/procd_set_param file \/etc\/adblocklist/d' "$INIT"
    mkdir -p "$IKP_DIR/root/etc/adblocklist"
    : > "$IKP_DIR/root/etc/adblocklist/adblock"
    : > "$IKP_DIR/root/etc/adblocklist/adblockip"

    # acl 默认 2 = HTTP+HTTPS 全拦
    sed -i "s/option koolproxy_acl_default '1'/option koolproxy_acl_default '2'/" "$CFG"
    # 默认不启用：AdMask 已接管 80/443，两者同时开会抢 nat/tproxy
    sed -i "s/option enabled '1'/option enabled '0'/" "$CFG"

    chmod +x "$KP_DIR/koolproxy" "$KP_DIR/kpupdate" "$INIT" 2>/dev/null || true
    grep -n -E "acl_default|option enabled|procd_set_param command" "$CFG" "$INIT" | head -8
    echo "ikoolproxy OK: rules=$(ls -1 "$RULE_DIR" 2>/dev/null | wc -l) files, data=$(du -sh "$DATA_DIR" 2>/dev/null | cut -f1)"
else
    echo "ikoolproxy: clone failed"
fi

# ================= 2. AdMask（原生支持 AdGuard / uBO 规则）=================
UPDATE_PACKAGE "admask" "ilxp/admask-openwrt" "main" "pkg" "luci-app-admask"

if [ -d "./package/admask" ]; then
    # 默认启用；防火墙接管 80/443
    sed -i "s/option enabled '0'/option enabled '1'/" ./package/admask/files/etc/config/admask
    chmod +x ./package/admask/files/bin/admask-enc-linux-arm64 ./package/admask/files/bin/adblock-engine-linux-arm64 2>/dev/null || true
    grep -n -E "option enabled|redirect_ports|adblock_engine" ./package/admask/files/etc/config/admask | head -6
    ls -l ./package/admask/files/bin/admask-enc-linux-arm64 ./package/admask/files/bin/adblock-engine-linux-arm64
    echo "admask OK"
else
    echo "admask: clone failed"
fi

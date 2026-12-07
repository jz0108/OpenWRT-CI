#!/bin/bash
# iKoolProxy：拉取源码、修正依赖、预置规则、修复自停与证书问题、默认启用

UPDATE_PACKAGE "ikoolproxy" "ilxp/luci-app-ikoolproxy" "main" "" "koolproxy"

IKP_DIR="./package/luci-app-ikoolproxy"
KP_DIR="$IKP_DIR/root/usr/share/koolproxy"
DATA_DIR="$KP_DIR/data"
RULE_DIR="$DATA_DIR/rules"
INIT="$IKP_DIR/root/etc/init.d/koolproxy"

if [ -d "$IKP_DIR" ]; then
    # @BUSYBOX_CONFIG_DIFF 是 busybox 编译符号依赖，换成真实包 diffutils
    sed -i 's/+@BUSYBOX_CONFIG_DIFF/+diffutils/g; s/++diffutils/+diffutils/g' "$IKP_DIR/Makefile"

    # 预置规则：固件自带规则，刷机后无需联网下载即可过滤
    mkdir -p "$RULE_DIR"
    for RULE in koolproxy.txt daily.txt kp.dat yhosts.txt adg.txt steven.txt antiad.txt adgk.txt; do
        if curl -fsSL --retry 3 -o "$RULE_DIR/$RULE" "https://cdn.jsdelivr.net/gh/ilxp/koolproxy@main/rules/$RULE"; then
            echo "rule $RULE: $(wc -c < "$RULE_DIR/$RULE") bytes"
        else
            echo "rule download FAILED: $RULE"
            rm -f "$RULE_DIR/$RULE"
        fi
    done
    if curl -fsSL --retry 3 -o "$KP_DIR/dnsmasq.adblock" "https://cdn.jsdelivr.net/gh/ilxp/koolproxy@main/rules/dnsmasq.adblock"; then
        echo "rule dnsmasq.adblock: $(wc -c < "$KP_DIR/dnsmasq.adblock") bytes"
    else
        echo "rule download FAILED: dnsmasq.adblock"
    fi
    find "$RULE_DIR" -type f -size 0 -delete

    # 修复 1（关键）：pre_start 里"nat 跳转已存在就直接 return 0"，
    # 导致防火墙重载 / uci commit 触发 reload 之后，进程再也不会被拉起，表现为"服务自己停了"
    sed -i 's#^\([[:space:]]*\)iptables -t nat -C PREROUTING -p tcp -j KOOLPROXY.*#\1flush_nat#' "$INIT"

    # 修复 2：证书检测路径写错（data/cert vs data/certs），会每次开机重生成 CA，客户端装过的证书全部失效
    sed -i 's|\$KP_DIR/data/cert/ca.crt|$KP_DIR/data/certs/ca.crt|g' "$INIT"

    # 修复 3：respawn 显式设为"无限重试"，避免崩溃几次后被 procd 放弃
    sed -i 's#^\([[:space:]]*\)procd_set_param respawn$#\1procd_set_param respawn 3600 5 0#' "$INIT"

    # 修复 4：构建期生成并内置 CA（/usr 是只读 squashfs，运行时生成必然失败）
    if [ -f "$DATA_DIR/gen_ca.sh" ]; then
        ( cd "$DATA_DIR" && sh ./gen_ca.sh ) || echo "gen_ca failed"
        ls -l "$DATA_DIR/certs" "$DATA_DIR/private" 2>&1
    fi

    # 修复 5：上游 koolproxy_ipset.conf 是 0 字节，ipset 模式下 dnsmasq 加载空配置
    if [ ! -s "$KP_DIR/koolproxy_ipset.conf" ]; then
        printf '%s\n' \
            'ipset=/doubleclick.net/black_koolproxy' \
            'ipset=/googlesyndication.com/black_koolproxy' \
            'ipset=/googleadservices.com/black_koolproxy' \
            'ipset=/googletagmanager.com/black_koolproxy' \
            'ipset=/google-analytics.com/black_koolproxy' \
            'ipset=/adservice.google.com/black_koolproxy' \
            'ipset=/ads.yahoo.com/black_koolproxy' \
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
        echo "koolproxy_ipset.conf: $(wc -c < "$KP_DIR/koolproxy_ipset.conf") bytes"
    fi

    # 修复 6：/usr 是只读 squashfs，开机把 data 目录用可写副本（/etc/koolproxy_data）绑定挂载上去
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

    # 修复 7：防进程退出导致服务"自己停"
    # koolproxy 3.8.5 是老的 C 程序（内部大量 assert、线程池固定=CPU 数），
    # 视频站一开就并发上百条 HTTPS 连接，容易 session_create/epoll/内存失败而退出；
    # 而且 3000 端口残留会让下次拉起时 "can not listen on socket" 立刻退出。
    # 这里用守护循环兜底：先清残留进程、等端口释放，再拉起；日志写文件而不是灌进 procd 管道。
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
	while netstat -tln 2>/dev/null | grep -q ':3000 '; do
		n=$((n+1)); [ "$n" -ge 8 ] && break; sleep 1
	done
	s=$(date +%s)
	echo "$(date '+%F %T') start avail=$(awk '/MemAvailable/{print $2}' /proc/meminfo)k" >> "$L"
	"$B" --mark --ttl 160 -l 3 >> "$G" 2>&1
	rc=$?
	u=$(( $(date +%s) - s ))
	echo "$(date '+%F %T') EXIT rc=$rc up=${u}s avail=$(awk '/MemAvailable/{print $2}' /proc/meminfo)k" >> "$L"
	dmesg 2>/dev/null | tail -n 2 | sed 's/^/  dmesg: /' >> "$L"
	if [ "$u" -lt 20 ]; then sleep 10; else sleep 2; fi
done
EOS
    chmod +x "$KP_DIR/kpguard.sh"
    sed -i 's#^\([[:space:]]*\)procd_set_param command /usr/share/koolproxy/koolproxy$#\1procd_set_param command /usr/share/koolproxy/kpguard.sh#' "$INIT"

    # 修复 8：koolproxy 的输出灌进 procd 管道，连接一多就会把管道堵死（表现像卡死/退出），改成写日志文件
    sed -i '/^[[:space:]]*procd_set_param stdout 1[[:space:]]*$/d; /^[[:space:]]*procd_set_param stderr 1[[:space:]]*$/d' "$INIT"

    # 修复 9：/etc/adblocklist/* 是 adblock 插件才有的路径，本固件不存在，去掉 file 监控，避免 procd 误判需要重载
    sed -i '/procd_set_param file \/etc\/adblocklist/d' "$INIT"
    mkdir -p "$IKP_DIR/root/etc/adblocklist"
    : > "$IKP_DIR/root/etc/adblocklist/adblock"
    : > "$IKP_DIR/root/etc/adblocklist/adblockip"

    # 修复 10（关键，过滤无效的真凶）：配置里 acl 默认是 '1' = KP_HTTP，只拦 80 端口，
    # 现代站点全走 443，等于没过滤。改成 '2' = KP_HTTPS（80+443 全拦）。
    sed -i "s/option koolproxy_acl_default '1'/option koolproxy_acl_default '2'/" "$IKP_DIR/root/etc/config/koolproxy"
    grep -n -E "procd_set_param command|acl_default" "$INIT" "$IKP_DIR/root/etc/config/koolproxy"

    chmod +x "$KP_DIR/koolproxy" "$KP_DIR/kpupdate" "$INIT" 2>/dev/null || true

    # 原版默认 enabled '0'，刷完要手动开启；这里改为默认启用
    sed -i "s/option enabled '0'/option enabled '1'/" "$IKP_DIR/root/etc/config/koolproxy"

    echo "ikoolproxy: $(grep -m1 'LUCI_DEPENDS' "$IKP_DIR/Makefile")"
    echo "ikoolproxy: $(grep -m1 'option enabled' "$IKP_DIR/root/etc/config/koolproxy")"
    echo "ikoolproxy: rules=$(ls -1 "$RULE_DIR" | wc -l) files, data=$(du -sh "$DATA_DIR" | cut -f1)"
else
    echo "ikoolproxy: clone failed"
fi
#1. Система та мережеві інтерфейси
hostnamectl
ip -br addr
ip route
ip rule


#2. WireGuard і мережеві правила
sudo wg show
sudo nft list ruleset
sudo iptables-save


#3. Відкриті порти та служби
sudo ss -tulpn
systemctl --type=service --state=running
systemctl list-timers --all


#4. Вебсервер та додаткове ПЗ
ps aux --sort=-%mem | head -25
systemctl list-unit-files --type=service --state=enabled
docker ps -a 2>/dev/null


#5. Планувальники та дисковий простір
sudo crontab -l
crontab -l
df -h
lsblk
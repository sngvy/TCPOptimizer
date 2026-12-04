# TCPOptimizer

## Описание

Оптимизация сетевого стека Linux через sysctl, настройку очередей передачи и fq_codel с учётом RAM, CPU и возможностей ядра. Конфликтующие настройки sysctl комментируются обратимо.

Профиль оптимизации определяется автоматически.

Поддерживаемые системы: Linux; root, systemd, sysctl, ip, tc.

## Установка

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/TCPOptimizer/main/TCPOptimizer.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s")'
```

Дополнительные параметры запуска:

- `--keep-thp` — не изменять текущий режим Transparent Huge Pages и отключить автозапуск их отключения. Уже отключённые THP не включаются на лету.

## Настройка

Дополнительные настройки при установке не запрашиваются.

## Удаление

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/TCPOptimizer/main/TCPOptimizer.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s") --uninstall'
```

Удаляются собственная конфигурация и автозапуск, восстанавливаются ранее закомментированные настройки sysctl. Текущие параметры ядра, qdisc и THP не сбрасываются на лету; для их сброса запланируйте перезагрузку. Общее udev-правило сохраняется, пока установлен EthOptimizer.

## Файлы и службы

| Путь | Назначение |
|---|---|
| `/etc/sysctl.d/90-tcpoptimizer.conf` | Параметры сетевого стека |
| `/etc/udev/rules.d/99-network-txqueuelen.rules` | Общее с EthOptimizer правило для txqueuelen |
| `/usr/local/bin/tcpoptimizer-qdisc.sh` | Применение fq_codel |
| `/usr/local/bin/disable-thp.sh` | Отключение THP (при наличии) |

| Служба | Назначение |
|---|---|
| `fq-codel-*.service` | Настройка очередей интерфейсов (при наличии) |
| `disable-thp.service` | Отключение Transparent Huge Pages (при наличии) |

## Диагностика

```bash
# Размеры буферов TCP
sysctl net.ipv4.tcp_rmem net.ipv4.tcp_wmem

# Сетевые интерфейсы и очереди передачи
ip link show

# Дисциплины очередей
tc qdisc show

# Состояние службы отключения THP (при наличии)
systemctl status disable-thp.service

# Текущий режим THP (при поддержке ядром)
cat /sys/kernel/mm/transparent_hugepage/enabled
```

#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C.UTF-8
missing=()
for p in python3 python3-venv curl ca-certificates iputils-ping; do dpkg -s "$p" 2>/dev/null | grep -q 'Status: install ok installed' || missing+=("$p"); done
if ((${#missing[@]})); then
  root=(); if ((EUID != 0)); then root=(sudo); fi
  "${root[@]}" apt-get update
  "${root[@]}" apt-get install -y "${missing[@]}"
fi
cache="${XDG_CACHE_HOME:-$HOME/.cache}/socks5-speedtest-v2"
mkdir -p "$cache"
[[ -x "$cache/venv/bin/python" ]] || python3 -m venv "$cache/venv"
py="$cache/venv/bin/python"
"$py" -c 'import socks, requests, speedtest' 2>/dev/null || "$py" -m pip install 'requests[socks]' speedtest-cli
work=$(mktemp -d); chmod 700 "$work"; trap 'rm -rf "$work"' EXIT
cat > "$work/test.py" <<'PY'
import concurrent.futures as cf
import getpass, ipaddress, json, os, re, socket, statistics, subprocess, sys, time, tempfile
from urllib.parse import quote, urlsplit
import requests, socks

# Clear inherited proxy settings for this process only.
for k in list(os.environ):
    if k.lower().endswith('_proxy'): os.environ.pop(k)

def input_proxy():
    raw=getpass.getpass('SOCKS5 (IP:PORT[:USER:PASS] 或 socks5://USER:PASS@IP:PORT): ')
    if '://' in raw:
        from urllib.parse import unquote
        p=urlsplit(raw)
        if p.scheme not in ('socks5','socks5h'): raise ValueError('仅支持 SOCKS5')
        return p.hostname,p.port,unquote(p.username or ''),unquote(p.password or '')
    a=raw.split(':',3)
    if len(a) not in (2,4): raise ValueError('格式错误，IPv6 请使用 URL 格式')
    return a[0],int(a[1]),*(a[2:] or ['', ''])

host,port,user,pw=input_proxy()
if not host or not port or not 1<=port<=65535 or bool(user)!=bool(pw) or any(len(x.encode())>255 for x in (user,pw)) or any(c in host+user+pw for c in '\r\n\x00') or ':' in user: sys.exit('代理参数不合法')
addr=f'[{host}]' if ':' in host else host
work=os.path.dirname(__file__)

def clean(s):
    s=str(s)
    for secret in (pw,quote(pw,safe='')):
        if secret: s=s.replace(secret,'***')
    return s

def esc(s): return s.replace('\\','\\\\').replace('"','\\"')

def curl_config(mode):
    p=os.path.join(work,mode+'.conf')
    with open(p,'w') as f:
        f.write(f'proxy = "{mode}://{esc(addr)}:{port}"\n')
        if user: f.write(f'proxy-user = "{esc(user)}:{esc(pw)}"\n')
    os.chmod(p,0o600)
    return p
configs={m:curl_config(m) for m in ('socks5h','socks5')}

def proxy_url(mode):
    auth=f'{quote(user,safe="")}:{quote(pw,safe="")}@' if user else ''
    return f'{mode}://{auth}{addr}:{port}'

def curl_probe(url,mode,limit=35,upload=None,body=False):
    fd,path=tempfile.mkstemp(dir=work); os.close(fd)
    try:
        args=['curl','-q','--config',configs[mode],'--noproxy','','-sS','--http1.1','--connect-timeout','15','--max-time',str(limit),'-H','Accept-Encoding: identity','-o',path if body else '/dev/null','-w','%{http_code}|%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{time_total}|%{size_download}|%{size_upload}',url]
        if upload: args+=['-H','Content-Type: application/octet-stream','-H','Expect:','--data-binary','@'+upload]
        r=subprocess.run(args,capture_output=True,text=True,timeout=limit+5)
        code,tcp,tls,ttfb,total,down,up=r.stdout.strip().split('|')
        d=dict(code=int(code),tcp=float(tcp),tls=float(tls),ttfb=float(ttfb),total=float(total),down=float(down),up=float(up),engine='curl/'+mode,rc=r.returncode,error=clean(r.stderr.strip()))
        if body and r.returncode==0:
            with open(path,'rb') as f: d['body']=f.read(65536).decode(errors='replace')
        return d
    finally: os.unlink(path)

def python_probe(url,mode,body=False):
    with requests.Session() as s:
        s.trust_env=False
        s.proxies={'http':proxy_url(mode),'https':proxy_url(mode)}
        start=time.monotonic()
        with s.get(url,timeout=(15,25),allow_redirects=False,stream=True) as r:
            ttfb=time.monotonic()-start
            data=bytearray()
            for chunk in r.iter_content(8192):
                if body: data.extend(chunk)
                if len(data)>65536 or time.monotonic()-start>35: raise TimeoutError('响应过大或超时')
            return dict(code=r.status_code,tcp=None,tls=None,ttfb=ttfb,total=time.monotonic()-start,engine='PySocks/'+mode,rc=0,error='',body=data.decode(errors='replace'))

def probe(url,body=False,expected=None):
    errors=[]; response=None
    for engine,mode in [('curl','socks5h'),('python','socks5h'),('curl','socks5'),('python','socks5')]:
        try:
            d=curl_probe(url,mode,body=body) if engine=='curl' else python_probe(url,mode,body)
            if d['rc']==0 and d['code']:
                if expected is None or d['code'] in expected: return d,errors
                response=d
                # A valid HTTP response is evidence of connectivity, not a transport failure.
                return response,errors
            errors.append(f'{d["engine"]}: curl {d["rc"]} {d["error"]}')
        except Exception as e: errors.append(f'{engine}/{mode}: {clean(e)}')
    return response,errors

def ms(v): return '—' if v is None else f'{v*1000:.1f} ms'
def measure(name,func):
    vals=[]; errors=[]
    for _ in range(5):
        start=time.monotonic()
        try: func(); vals.append((time.monotonic()-start)*1000)
        except Exception as e: errors.append(clean(e))
    print(f'{name}: '+(f'平均 {statistics.mean(vals):.2f} ms | 中位 {statistics.median(vals):.2f} ms | 最低 {min(vals):.2f} ms' if vals else '失败')+f' | 成功 {len(vals)}/5')
    if errors: print('  '+errors[-1])

def tcp():
    with socket.create_connection((host,port),timeout=8): pass

def handshake():
    def recv(s,n):
        b=b''
        while len(b)<n:
            x=s.recv(n-len(b))
            if not x: raise EOFError('连接提前关闭')
            b+=x
        return b
    with socket.create_connection((host,port),timeout=10) as s:
        s.sendall(b'\x05\x02\x00\x02' if user else b'\x05\x01\x00')
        v,m=recv(s,2)
        if v!=5: raise ValueError('非 SOCKS5 响应')
        if m==2 and user:
            u,p=user.encode(),pw.encode(); s.sendall(bytes([1,len(u)])+u+bytes([len(p)])+p)
            if recv(s,2)!=b'\x01\x00': raise ValueError('认证失败')
        elif m!=0: raise ValueError(f'认证方式不支持: {m}')

print(f'\n代理地址: {addr}:{port}',flush=True)
print('\n--- 测试机到代理 ---',flush=True)
r=subprocess.run(['ping','-n','-c','4','-W','2',host],capture_output=True,text=True)
print('ICMP: '+ ' | '.join(x for x in r.stdout.splitlines() if 'packet loss' in x or 'min/avg' in x) if r.stdout else 'ICMP 无响应或不可用')
measure('TCP 连接',tcp); measure('SOCKS5 握手/认证（含 TCP）',handshake)

print('\n--- 网站访问延迟（每站 2 次，站点间并行） ---',flush=True)
urls=[('Google-204','https://www.google.com/generate_204',{204}),('Cloudflare','https://www.cloudflare.com/cdn-cgi/trace',{200}),('Cloudflare-Speed','https://speed.cloudflare.com/',{200}),('Google-HTTP','http://www.google.com/generate_204',{204}),('IPify','https://api.ipify.org',{200}),('GitHub','https://github.com/',{200}),('YouTube','https://www.youtube.com/generate_204',{204})]
def website(item):
    name,url,expected=item
    rows=[]
    for _ in range(2):
        d,errors=probe(url,expected=expected)
        if d: rows.append(f'HTTP {d["code"]} '+('正常' if d['code'] in expected else '非预期')+f' | {d["engine"]} | TCP {ms(d["tcp"])} | TLS完成 {ms(d["tls"])} | 首字节 {ms(d["ttfb"])} | 总计 {ms(d["total"])}')
        else: rows.append('失败')
        rows.extend('  回退/错误: '+e for e in errors)
    return name,rows
with cf.ThreadPoolExecutor(max_workers=3) as ex:
    for name,rows in ex.map(website,urls):
        print(name+':',flush=True)
        for row in rows: print('  '+row,flush=True)

print('\n--- 出口 IP ---',flush=True)
exit_ip=''; country=''; city=''
for name,url in [('IPify','https://api.ipify.org'),('Cloudflare','https://www.cloudflare.com/cdn-cgi/trace'),('IPinfo','https://ipinfo.io/json'),('IPapi','https://ipapi.co/json/')]:
    d,errs=probe(url,body=True)
    try:
        if not d or d['code']!=200: raise ValueError('无有效 HTTP 200')
        body=d['body']; obj=json.loads(body) if body.lstrip().startswith('{') else {}
        ip=obj.get('ip') or (re.search(r'^ip=(.+)$',body,re.M).group(1) if name=='Cloudflare' else body.strip())
        ip=str(ipaddress.ip_address(ip.strip())); print(f'{name}: {ip} ({d["engine"]})')
        if not exit_ip: exit_ip=ip
        if ip==exit_ip:
            country=country or obj.get('country_code') or obj.get('country',''); city=city or obj.get('city','')
    except Exception as e: print(f'{name}: {clean(e)}; '+ '; '.join(errs))
    if exit_ip and country: break

# Isolate speedtest's socket monkeypatch in a subprocess, so other tests cannot inherit it.
print('\n--- Speedtest.net ---',flush=True)
helper=r'''
import sys,json,socket,socks
p=json.load(sys.stdin); h,port,u,pw,cc,city=p
socks.set_default_proxy(socks.SOCKS5,h,port,rdns=True,username=u or None,password=pw or None)
socket.socket=socks.socksocket
def connect(address,timeout=socket._GLOBAL_DEFAULT_TIMEOUT,source_address=None):
    return socks.create_connection(address,timeout=None if timeout is socket._GLOBAL_DEFAULT_TIMEOUT else timeout,source_address=source_address,proxy_type=socks.SOCKS5,proxy_addr=h,proxy_port=port,proxy_rdns=True,proxy_username=u or None,proxy_password=pw or None)
socket.create_connection=connect
import speedtest
s=speedtest.Speedtest(secure=True,timeout=20)
client=s.config.get('client',{}); cc=cc or client.get('country','')
all_servers=[v for group in s.get_servers().values() for v in group]
same=[v for v in all_servers if v.get('cc','').casefold()==cc.casefold()]
local=[v for v in same if city and v.get('name','').split(',')[0].strip().casefold()==city.casefold()]
last=None
for label,items in [('同城',local),('同国',same),('自动',all_servers)]:
    if not items: continue
    try:
        best=s.get_best_server(sorted(items,key=lambda v:float(v.get('d',0)))[:10]); break
    except Exception as e: last=e
else: raise RuntimeError(str(last or '无测速服务器'))
print(json.dumps({'client':client,'selection':label,'server':best,'ping':s.results.ping,'download':s.download()/1e6,'upload':s.upload(pre_allocate=False)/1e6}))
'''
try:
    r=subprocess.run([sys.executable,'-c',helper],input=json.dumps([host,port,user,pw,country,city]),capture_output=True,text=True,timeout=300)
    if r.returncode: raise RuntimeError(clean(r.stderr[-1800:]))
    d=json.loads(r.stdout); b=d['server']; cl=d['client']
    print(f'出口: {cl.get("ip")} / {cl.get("country")} | 节点: {b.get("sponsor")} / {b.get("name")} / {b.get("country")} ({d["selection"]})')
    print(f'Ping {d["ping"]:.2f} ms | 下载 {d["download"]:.2f} Mbps | 上传 {d["upload"]:.2f} Mbps')
    if not exit_ip:
        try: exit_ip=str(ipaddress.ip_address(cl.get('ip','')))
        except ValueError: pass
except Exception as e: print('Speedtest 失败: '+clean(e))

print('\n--- 额外单连接 HTTP 测速（各项串行） ---',flush=True)
size=10_000_000; upsize=5_000_000
payload=os.path.join(work,'payload.bin')
with open(payload,'wb') as f: f.write(os.urandom(upsize))
def throughput(name,url,expected,upload=None):
    for mode in ('socks5h','socks5'):
        try:
            d=curl_probe(url,mode,limit=75,upload=upload)
            n=d['up'] if upload else d['down']
            if d['rc']==0 and 200<=d['code']<300 and n==expected and d['total']>0:
                print(f'{name}: {n*8/d["total"]/1e6:.2f} Mbps | {n/1e6:.2f} MB | {d["total"]:.2f}s | {mode}',flush=True); return
            print(f'{name} {mode}: 失败/未完成 (HTTP {d["code"]}, curl {d["rc"]}, {n:.0f}/{expected} bytes) {d["error"]}',flush=True)
        except Exception as e: print(f'{name} {mode}: {clean(e)}',flush=True)
throughput('Cloudflare 下载',f'https://speed.cloudflare.com/__down?bytes={size}',size)
throughput('Cloudflare 上传','https://speed.cloudflare.com/__up',upsize,payload)
throughput('OVH 法国下载','https://proof.ovh.net/files/10Mb.dat',10485760)
throughput('LibreSpeed NYC 下载','https://nyc.speedtest.clouvider.net/backend/garbage.php?ckSize=10',10485760)
throughput('LibreSpeed NYC 上传','https://nyc.speedtest.clouvider.net/backend/empty.php',upsize,payload)
print(f'\n================ 最终出口 IP: {exit_ip or "未确认"} ================')
print('注：本地 DNS 回退仅改变域名解析位置，连接仍走 SOCKS5；单连接速率包含建连开销。')
PY
"$py" -u "$work/test.py"

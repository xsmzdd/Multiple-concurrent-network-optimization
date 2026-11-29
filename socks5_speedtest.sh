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

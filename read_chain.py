import json, urllib.request
from Crypto.Hash import keccak

RPC = "https://bsc-dataseed.binance.org/"
MINT = "0xc181d5f4B7B1534A4Cbf858561BfECB7189a2455"
TOKEN = "0xf2E77Fc2170a9b4bE96fe97A01972925327B856e"

def sel(sig):
    k = keccak.new(digest_bits=256)
    k.update(sig.encode())
    return "0x" + k.hexdigest()[:8]

def call(to, sig, params=None):
    data = sel(sig)
    if params:
        for p in params:
            data += p[2:].rjust(64, "0") if p.startswith("0x") else p.rjust(64, "0")
    payload = json.dumps({"jsonrpc":"2.0","id":1,"method":"eth_call","params":[{"to":to,"data":data},"latest"]}).encode()
    req = urllib.request.Request(RPC, data=payload, headers={"Content-Type":"application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        res = json.load(r)
    return res.get("result")

def bal(addr):
    payload = json.dumps({"jsonrpc":"2.0","id":1,"method":"eth_getBalance","params":[addr,"latest"]}).encode()
    req = urllib.request.Request(RPC, data=payload, headers={"Content-Type":"application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r).get("result")

def as_int(hexstr):
    return int(hexstr, 16) if hexstr else None

def as_addr(hexstr):
    return "0x" + hexstr[-40:] if hexstr else None

mint_views = ["owner()","treasury()","agentIdReader()","router()","ash()","totalMints()","totalBnbRaised()","lpReserveBnb()","treasuryForwarded()","lpMinted()","airdropMinted()","openedAt()","lastMintAt()","closedAt()","mintEnded()","poolFinalized()","paused()","mintWindowEndsAt()"]
token_views = ["owner()","minter()","pool()","poolUnlocked()","totalSupply()","totalMinted()","MAX_SUPPLY()"]

print("== MINT", MINT)
for v in mint_views:
    try:
        r = call(MINT, v)
        if v in ("owner()","treasury()","agentIdReader()","router()","ash()"):
            print(f"{v:24} {as_addr(r)}")
        elif v in ("mintEnded()","poolFinalized()","paused()"):
            print(f"{v:24} {bool(as_int(r))}")
        else:
            val = as_int(r)
            if "Bnb" in v or "Reserve" in v or "Forwarded" in v:
                print(f"{v:24} {val} wei = {val/1e18:.6f} BNB")
            elif v in ("openedAt()","lastMintAt()","closedAt()","mintWindowEndsAt()"):
                import datetime
                print(f"{v:24} {val} = {datetime.datetime.utcfromtimestamp(val) if val else 0} UTC" if val else f"{v:24} 0")
            else:
                print(f"{v:24} {val}")
    except Exception as e:
        print(f"{v:24} ERROR {e}")

print("== TOKEN", TOKEN)
for v in token_views:
    try:
        r = call(TOKEN, v)
        if v in ("owner()","minter()","pool()"):
            print(f"{v:24} {as_addr(r)}")
        elif v == "poolUnlocked()":
            print(f"{v:24} {bool(as_int(r))}")
        else:
            val = as_int(r)
            print(f"{v:24} {val} = {val/1e18:.2f} ASH")
    except Exception as e:
        print(f"{v:24} ERROR {e}")

b = as_int(bal(MINT))
print(f"mint contract BNB balance: {b/1e18:.6f} BNB")
b2 = as_int(bal(TOKEN))
print(f"token contract BNB balance: {b2/1e18:.6f} BNB")

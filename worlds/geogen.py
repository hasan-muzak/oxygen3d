"""Reads and writes projects of JangaFX GeoGen, which has no command line.

A project is a tree of maps, lists, numbers and strings. Vectors are tuples such
as ("f2", x, y); a string that came before is stored as its place in the file.
"""
import copy as _copy
import struct

copy = _copy.deepcopy


class Bytes(bytes):
    """A block of raw bytes."""


def load(path):
    d=open(path,'rb').read(); at=0
    def text(o): n=struct.unpack_from('<I',d,o)[0]; return d[o+4:o+4+n].decode()
    def value():
        nonlocal at
        t=d[at]; start=at; at+=1
        def take(f):
            nonlocal at
            v=struct.unpack_from('<'+f,d,at); at+=struct.calcsize('<'+f); return v
        if t==0x11:
            m={}
            while d[at]!=0x12:
                k=value(); m[k]=value()
            at+=1; return m
        if t==0x10:
            l=[]
            while d[at]!=0x12: l.append(value())
            at+=1; return l
        if t==1: return bool(take('B')[0])
        if t==5: return take('q')[0]
        if t==6: return ('i2',)+take('2q')
        if t==7: return ('i3',)+take('3q')
        if t==8: return ('i4',)+take('4q')
        if t==9: return take('d')[0]
        if t==0xa: return ('f2',)+take('2d')
        if t==0xb: return ('f3',)+take('3d')
        if t==0xc: return ('f4',)+take('4d')
        if t==0xd:
            n=take('I')[0]; v=d[at:at+n]; at+=n; return Bytes(v)
        if t==0xe:
            n=take('I')[0]; v=d[at:at+n].decode(); at+=n; return v
        if t==0xf:
            o=take('I')[0]; return text(o)
        raise ValueError('tag %#x at %d'%(t,start))
    v=value(); assert at==len(d),(at,len(d)); return v

def dump(v):
    out=bytearray(); seen={}
    def text(s):
        b=s.encode()
        if s in seen: out.extend(b'\x0f'+struct.pack('<I',seen[s])); return
        out.append(0xe)
        seen[s]=len(out)
        out.extend(struct.pack('<I',len(b))+b)
    def put(v):
        if isinstance(v,dict):
            out.append(0x11)
            for k,x in v.items(): text(k); put(x)
            out.append(0x12)
        elif isinstance(v,list):
            out.append(0x10)
            for x in v: put(x)
            out.append(0x12)
        elif isinstance(v,bool): out.extend(bytes([1,v]))
        elif isinstance(v,int): out.extend(b'\x05'+struct.pack('<q',v))
        elif isinstance(v,float): out.extend(b'\x09'+struct.pack('<d',v))
        elif isinstance(v,Bytes): out.extend(b'\x0d'+struct.pack('<I',len(v))+v)
        elif isinstance(v,str): text(v)
        else:
            k,n=v[0][0],int(v[0][1]); out.append((6 if k=='i' else 10)+n-2); out.extend(struct.pack('<%d%s'%(n,'q' if k=='i' else 'd'),*v[1:]))
    put(v); return bytes(out)

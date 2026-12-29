#!/usr/bin/env python3
import argparse
import base64
import datetime
import hashlib
import ipaddress
import json
import os
import platform
import random
import statistics
import struct
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
ARTIFACT = Path(os.getenv('NATIVE_CURL_XCFRAMEWORK', ROOT / 'NativeCurl/Artifacts/NativeCurlCore.xcframework')) / 'macos-arm64_x86_64'
STATIC = ['104.18.42.239', '172.64.145.17']
CANDIDATES = STATIC + ['172.64.145.1', '104.18.10.118', '104.18.11.118']
HOST = 'app-api.pixiv.net'
URL = 'https://app-api.pixiv.net/v2/search/autocomplete?word=cat'
QUERY_ID = 0x3141


def timestamp():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec='milliseconds')


def dns_query():
    name = b''.join(bytes([len(label)]) + label.encode('ascii') for label in HOST.split('.')) + b'\0'
    return struct.pack('!HHHHHH', QUERY_ID, 0x0100, 1, 0, 0, 0) + name + struct.pack('!HH', 1, 1)


def dns_name(data, offset):
    labels, end, seen = [], None, set()
    while True:
        if offset >= len(data) or offset in seen:
            raise ValueError('invalid DNS name')
        seen.add(offset)
        length = data[offset]
        if length & 0xc0 == 0xc0:
            if offset + 1 >= len(data):
                raise ValueError('truncated DNS pointer')
            if end is None:
                end = offset + 2
            offset = ((length & 0x3f) << 8) | data[offset + 1]
        elif length & 0xc0:
            raise ValueError('invalid DNS label')
        elif length == 0:
            return '.'.join(labels).lower(), end if end is not None else offset + 1
        else:
            if offset + 1 + length > len(data):
                raise ValueError('truncated DNS label')
            labels.append(data[offset + 1:offset + 1 + length].decode('ascii'))
            offset += 1 + length


def parse_dns(data):
    if len(data) < 12:
        raise ValueError('truncated DNS header')
    ident, flags, questions, answers, _, _ = struct.unpack_from('!HHHHHH', data)
    if ident != QUERY_ID or not flags & 0x8000 or flags & 0x7a0f or questions != 1 or not 0 < answers <= 64:
        raise ValueError('invalid DNS header or response code')
    name, offset = dns_name(data, 12)
    if name != HOST or offset + 4 > len(data) or struct.unpack_from('!HH', data, offset) != (1, 1):
        raise ValueError('unexpected DNS question')
    offset += 4
    records, aliases = [], {}
    for _ in range(answers):
        name, offset = dns_name(data, offset)
        if offset + 10 > len(data):
            raise ValueError('truncated DNS answer')
        kind, family, ttl, length = struct.unpack_from('!HHIH', data, offset)
        offset += 10
        if offset + length > len(data):
            raise ValueError('truncated DNS data')
        if kind == 1 and family == 1 and length == 4:
            records.append({'name': name, 'address': str(ipaddress.IPv4Address(data[offset:offset + 4])), 'ttl': ttl})
        elif kind == 5 and family == 1:
            target, end = dns_name(data, offset)
            if end > offset + length:
                raise ValueError('invalid DNS alias')
            aliases[name] = (target, ttl)
        offset += length
    current, visited, alias_ttl = HOST, {HOST}, 0xffffffff
    for _ in range(8):
        if current not in aliases:
            break
        current, ttl = aliases[current]
        if current in visited:
            raise ValueError('DNS alias loop')
        visited.add(current)
        alias_ttl = min(alias_ttl, ttl)
    selected, seen = [], set()
    for record in records:
        if record['name'] == current and record['address'] not in seen:
            record['ttl'] = min(record['ttl'], alias_ttl)
            selected.append(record)
            seen.add(record['address'])
            if len(selected) == 4:
                break
    return selected


def compile_probe(directory):
    executable = directory / 'transfer'
    subprocess.run(['xcrun', 'clang', '-O2', '-I', str(ARTIFACT / 'Headers'),
                    str(HERE / 'transfer.c'), str(ARTIFACT / 'libNativeCurlCore.a'),
                    '-lz', '-licucore', '-liconv', '-framework', 'Security',
                    '-framework', 'CoreFoundation', '-framework', 'SystemConfiguration',
                    '-o', str(executable)], check=True)
    return executable


def transfer(executable, directory, kind, ip, url, host, accept, round_number=None):
    body_file = directory / 'body'
    started = timestamp()
    process = subprocess.run([str(executable), host, ip, url, accept, str(body_file)],
                             capture_output=True, text=True, check=True, timeout=8)
    fields = process.stdout.rstrip('\n').split('\t')
    if len(fields) != 12:
        raise RuntimeError('unexpected probe output')
    code, status, version, verify, ready = map(int, fields[:5])
    connect, handshake, first_byte, total, size = map(int, fields[7:])
    if code == 28:
        outcome = 'response_after_headers_timeout' if ready and first_byte else ('response_header_timeout' if ready else 'connect_or_handshake_timeout')
    elif code:
        outcome = 'transport_error'
    elif status < 200 or status >= 300:
        outcome = 'http_error'
    else:
        outcome = 'http_success'
    record = {'type': kind, 'started_at': started, 'ended_at': timestamp(), 'round': round_number,
              'requested_ip': ip, 'actual_ip': fields[5] or None, 'curl_code': code,
              'outcome': outcome, 'http_status': status or None, 'http_version_code': version,
              'http_version': {0: None, 1: '1.0', 2: '1.1', 3: '2', 30: '3'}.get(version, 'unknown'),
              'tls_verify_result': verify if handshake or ready else None, 'send_phase_reached': bool(ready),
              'content_type': fields[6] or None, 'body_bytes': size,
              'connect_us': connect or None, 'tls_handshake_us': handshake or None,
              'first_byte_us': first_byte or None, 'total_us': total}
    data = body_file.read_bytes()
    if kind == 'doh':
        if code == 0 and 200 <= status < 300 and fields[6].split(';')[0].strip().lower() == 'application/dns-message':
            try:
                record['a_records'] = parse_dns(data)
                record['dns_valid'] = bool(record['a_records'])
            except (ValueError, UnicodeDecodeError, struct.error) as error:
                record['dns_valid'] = False
                record['dns_error'] = str(error)
        else:
            record['dns_valid'] = False
    else:
        try:
            obj = json.loads(data)
            record['json_valid'] = True
            record['json_shape'] = 'object' if isinstance(obj, dict) else type(obj).__name__
            record['json_keys'] = sorted(obj) if isinstance(obj, dict) else []
        except (ValueError, UnicodeDecodeError):
            record['json_valid'] = False
        record['api_sanity_ok'] = (code == 0 and status == 200 and version == 30 and record['json_valid']
                                   and fields[6].split(';')[0].strip().lower() == 'application/json'
                                   and isinstance(obj, dict) and isinstance(obj.get('tags'), list)
                                   and all(isinstance(tag, dict) and isinstance(tag.get('name'), str) for tag in obj['tags']))
    return record


def summarize(records):
    attempts = [r for r in records if r['type'] == 'edge']
    dns = [r for r in records if r['type'] == 'doh']
    dynamic = sorted({a['address'] for r in dns for a in r.get('a_records', [])})
    per_ip = {}
    for ip in CANDIDATES:
        rows = [r for r in attempts if r['requested_ip'] == ip]
        handshake = [r['tls_handshake_us'] for r in rows if r['tls_handshake_us'] is not None]
        completed = [r['total_us'] for r in rows if r['curl_code'] == 0]
        per_ip[ip] = {'attempts': len(rows), 'outcomes': [r['outcome'] for r in rows],
                      'http3_responses': sum(r['http_version'] == '3' and r['http_status'] is not None for r in rows),
                      'api_sanity_successes': sum(r['api_sanity_ok'] for r in rows),
                      'median_handshake_us': int(statistics.median(handshake)) if handshake else None,
                      'median_completed_total_us': int(statistics.median(completed)) if completed else None,
                      'in_doh_answers': ip in dynamic, 'app_static': ip in STATIC}
    joint = []
    for number in sorted({r['round'] for r in attempts}):
        rows = [r for r in attempts if r['round'] == number]
        transport_failures = [r['requested_ip'] for r in rows if r['curl_code'] != 0]
        http_failures = [r['requested_ip'] for r in rows if r['outcome'] != 'http_success']
        sanity_failures = [r['requested_ip'] for r in rows if not r['api_sanity_ok']]
        joint.append({'round': number, 'transport_failed_ips': transport_failures,
                      'http_failed_ips': http_failures, 'api_sanity_failed_ips': sanity_failures,
                      'all_transport_failed': len(transport_failures) == len(CANDIDATES),
                      'both_app_static_transport_failed': all(ip in transport_failures for ip in STATIC),
                      'all_api_sanity_failed': len(sanity_failures) == len(CANDIDATES)})
    return {'type': 'summary', 'at': timestamp(), 'doh_answer_ips': dynamic,
            'doh_only_unprobed_ips': sorted(set(dynamic) - set(CANDIDATES)),
            'per_ip': per_ip, 'joint': joint}


def main():
    parser = argparse.ArgumentParser(description='Bounded HTTP/3 comparison using the project native libcurl')
    parser.add_argument('--rounds', type=int, choices=range(1, 5), default=3)
    parser.add_argument('--seed', type=int, default=2026)
    parser.add_argument('--output', type=Path, help='JSONL output (default: stdout)')
    args = parser.parse_args()
    if args.output and args.output.exists():
        parser.error('Choose a new output path to preserve previous results')
    query = base64.urlsafe_b64encode(dns_query()).decode('ascii').rstrip('=')
    doh_url = 'https://cloudflare-dns.com/dns-query?dns=' + query
    records = []
    with tempfile.TemporaryDirectory(prefix='pixiv-edge-lab-') as temp:
        directory = Path(temp)
        executable = compile_probe(directory)
        digest = hashlib.sha256()
        with (ARTIFACT / 'libNativeCurlCore.a').open('rb') as artifact:
            for chunk in iter(lambda: artifact.read(1024 * 1024), b''):
                digest.update(chunk)
        metadata = {'type': 'metadata', 'started_at': timestamp(), 'rounds': args.rounds, 'seed': args.seed,
                    'platform': platform.platform(), 'machine': platform.machine(),
                    'native_curl': subprocess.check_output([str(executable), '--version'], text=True).strip(),
                    'native_artifact_sha256': digest.hexdigest(),
                    'connect_timeout_ms': 3000, 'total_timeout_ms': 5000,
                    'proxy': 'disabled', 'tls_peer_and_hostname_verification': True,
                    'endpoint': URL, 'static_candidates': STATIC, 'all_candidates': CANDIDATES}
        records.append(metadata)
        records.append(transfer(executable, directory, 'doh', STATIC[0], doh_url, 'cloudflare-dns.com', 'application/dns-message'))
        rng = random.Random(args.seed)
        for number in range(1, args.rounds + 1):
            ips = CANDIDATES.copy()
            rng.shuffle(ips)
            for ip in ips:
                records.append(transfer(executable, directory, 'edge', ip, URL, HOST, 'application/json', number))
        records.append(transfer(executable, directory, 'doh', STATIC[1], doh_url, 'cloudflare-dns.com', 'application/dns-message'))
    records.append(summarize(records))
    text = ''.join(json.dumps(record, ensure_ascii=False, sort_keys=True) + '\n' for record in records)
    if args.output:
        with args.output.open('x', encoding='utf-8') as output:
            output.write(text)
    else:
        print(text, end='')


if __name__ == '__main__':
    main()

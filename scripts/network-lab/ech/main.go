package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

const resolver = "https://223.5.5.5/dns-query"
const configName = "cloudflare-ech.com"

var innerName = "www.pixiv.net"
var destinations = []string{"104.18.10.118", "104.18.11.118"}

type dnsResult struct {
	Config     []byte
	TTL        uint32
	Age        uint64
	AgePresent bool
	Lifetime   time.Duration
	NoStore    bool
}

type cache struct {
	entry         dnsResult
	expires       time.Time
	queries, hits int
	fetch         func() (dnsResult, error)
	now           func() time.Time
}

func fresh(now, expires time.Time) bool {
	// Require both clocks: monotonic time can pause while a laptop sleeps.
	return now.Before(expires) && now.Round(0).Before(expires.Round(0))
}

func (c *cache) get() (dnsResult, string, error) {
	if len(c.entry.Config) != 0 && fresh(c.now(), c.expires) {
		c.hits++
		return c.entry, "cache", nil
	}
	// Start the lifetime before the request so latency cannot extend expiry.
	start := c.now()
	c.queries++
	r, err := c.fetch()
	if err != nil {
		return dnsResult{}, "", err
	}
	c.entry, c.expires = r, start.Add(r.Lifetime)
	if !fresh(c.now(), c.expires) {
		return dnsResult{}, "", errors.New("DNS response expired before use")
	}
	if r.NoStore {
		c.entry = dnsResult{}
	}
	return r, "resolver", nil
}

func dnsQuery() []byte {
	q := []byte{0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0}
	for _, label := range strings.Split(configName, ".") {
		q = append(q, byte(len(label)))
		q = append(q, label...)
	}
	return append(q, 0, 0, 65, 0, 1)
}

// name handles DNS compression and returns the position after the original name.
func name(b []byte, pos int) (string, int, error) {
	var parts []string
	next := -1
	for range 128 {
		if pos >= len(b) {
			return "", 0, errors.New("truncated DNS name")
		}
		n := int(b[pos])
		pos++
		if n == 0 {
			if next < 0 {
				next = pos
			}
			return strings.ToLower(strings.Join(parts, ".")), next, nil
		}
		if n&0xc0 == 0xc0 {
			if pos >= len(b) {
				return "", 0, errors.New("truncated DNS pointer")
			}
			if next < 0 {
				next = pos + 1
			}
			pos = (n&0x3f)<<8 | int(b[pos])
			continue
		}
		if n&0xc0 != 0 || pos+n > len(b) {
			return "", 0, errors.New("invalid DNS label")
		}
		parts = append(parts, string(b[pos:pos+n]))
		pos += n
	}
	return "", 0, errors.New("DNS compression loop")
}

func parseDNS(b []byte, age uint64) (dnsResult, error) {
	if len(b) < 12 || binary.BigEndian.Uint16(b) != 0x1234 || b[2]&0x80 == 0 || b[2]&0x02 != 0 || b[3]&0x0f != 0 || binary.BigEndian.Uint16(b[4:6]) != 1 {
		return dnsResult{}, errors.New("invalid DNS response header")
	}
	question, pos, err := name(b, 12)
	if err != nil {
		return dnsResult{}, err
	}
	if pos+4 > len(b) || question != configName || binary.BigEndian.Uint16(b[pos:]) != 65 || binary.BigEndian.Uint16(b[pos+2:]) != 1 {
		return dnsResult{}, errors.New("unexpected DNS question")
	}
	pos += 4
	answers := int(binary.BigEndian.Uint16(b[6:8]))
	var selected dnsResult
	priority := uint16(65535)
	for range answers {
		owner, p, err := name(b, pos)
		if err != nil {
			return dnsResult{}, err
		}
		pos = p
		if pos+10 > len(b) {
			return dnsResult{}, errors.New("truncated DNS record")
		}
		typ, class, ttl, size := binary.BigEndian.Uint16(b[pos:]), binary.BigEndian.Uint16(b[pos+2:]), binary.BigEndian.Uint32(b[pos+4:]), int(binary.BigEndian.Uint16(b[pos+8:]))
		pos += 10
		end := pos + size
		if end > len(b) {
			return dnsResult{}, errors.New("truncated DNS rdata")
		}
		if owner == configName && typ == 65 && class == 1 {
			if size < 3 {
				return dnsResult{}, errors.New("short HTTPS record")
			}
			pri := binary.BigEndian.Uint16(b[pos:])
			target, p, err := name(b, pos+2)
			if err != nil || p > end {
				return dnsResult{}, errors.New("invalid HTTPS target")
			}
			if pri == 0 {
				return dnsResult{}, errors.New("HTTPS alias mode is not supported")
			}
			if target != "" && target != configName {
				return dnsResult{}, errors.New("unexpected HTTPS service target")
			}
			var ech []byte
			lastKey := -1
			for p < end {
				if p+4 > end {
					return dnsResult{}, errors.New("truncated HTTPS parameter")
				}
				key, n := int(binary.BigEndian.Uint16(b[p:])), int(binary.BigEndian.Uint16(b[p+2:]))
				p += 4
				if key <= lastKey || p+n > end {
					return dnsResult{}, errors.New("invalid HTTPS parameter")
				}
				lastKey = key
				if key == 0 {
					return dnsResult{}, errors.New("mandatory HTTPS parameters are not supported")
				}
				if key == 5 {
					ech = append([]byte(nil), b[p:p+n]...)
				}
				p += n
			}
			if len(ech) > 2 && int(binary.BigEndian.Uint16(ech)) == len(ech)-2 && pri < priority {
				selected = dnsResult{Config: ech, TTL: ttl, Age: age}
				priority = pri
			}
		}
		pos = end
	}
	if len(selected.Config) == 0 {
		return dnsResult{}, errors.New("no usable ECHConfigList in HTTPS answer")
	}
	if age >= uint64(selected.TTL) {
		return dnsResult{}, errors.New("DNS response expired according to Age")
	}
	selected.Lifetime = time.Duration(uint64(selected.TTL)-age) * time.Second
	return selected, nil
}

func applyCacheControl(r dnsResult, values []string) (dnsResult, error) {
	for _, value := range values {
		for _, directive := range strings.Split(value, ",") {
			parts := strings.SplitN(strings.TrimSpace(directive), "=", 2)
			switch strings.ToLower(parts[0]) {
			case "no-store", "no-cache":
				r.NoStore = true
			case "max-age":
				if len(parts) != 2 {
					return dnsResult{}, errors.New("invalid HTTP max-age")
				}
				seconds, err := strconv.ParseUint(strings.Trim(strings.TrimSpace(parts[1]), "\""), 10, 32)
				if err != nil || seconds <= r.Age {
					return dnsResult{}, errors.New("HTTP response expired according to max-age and Age")
				}
				remaining := time.Duration(seconds-r.Age) * time.Second
				if remaining < r.Lifetime {
					r.Lifetime = remaining
				}
			}
		}
	}
	return r, nil
}

func safeError(err error) string {
	var op *net.OpError
	if errors.As(err, &op) {
		return op.Op + ": " + op.Err.Error()
	}
	return err.Error()
}

func fetchDNS() (dnsResult, error) {
	transport := &http.Transport{Proxy: nil, DialContext: (&net.Dialer{Timeout: 5 * time.Second}).DialContext, TLSHandshakeTimeout: 5 * time.Second}
	defer transport.CloseIdleConnections()
	client := http.Client{Transport: transport, Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return errors.New("DoH redirect refused") }}
	req, err := http.NewRequest(http.MethodPost, resolver, bytes.NewReader(dnsQuery()))
	if err != nil {
		return dnsResult{}, err
	}
	req.Header.Set("Content-Type", "application/dns-message")
	req.Header.Set("Accept", "application/dns-message")
	resp, err := client.Do(req)
	if err != nil {
		return dnsResult{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 || !strings.HasPrefix(strings.ToLower(resp.Header.Get("Content-Type")), "application/dns-message") {
		return dnsResult{}, fmt.Errorf("DoH HTTP status/content-type: %d %q", resp.StatusCode, resp.Header.Get("Content-Type"))
	}
	if resp.TLS == nil || len(resp.TLS.VerifiedChains) == 0 {
		return dnsResult{}, errors.New("DoH TLS was not verified")
	}
	var age uint64
	ages := resp.Header.Values("Age")
	if len(ages) > 1 {
		return dnsResult{}, errors.New("multiple Age headers")
	}
	if len(ages) == 1 {
		age, err = strconv.ParseUint(strings.TrimSpace(ages[0]), 10, 32)
		if err != nil {
			return dnsResult{}, fmt.Errorf("invalid Age: %w", err)
		}
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 65536))
	if err != nil {
		return dnsResult{}, err
	}
	if len(body) == 65536 {
		return dnsResult{}, errors.New("oversized DNS response")
	}
	r, err := parseDNS(body, age)
	if err != nil {
		return dnsResult{}, err
	}
	r.AgePresent = len(ages) == 1
	return applyCacheControl(r, resp.Header.Values("Cache-Control"))
}

type observation struct {
	IP           string  `json:"ip"`
	Mode         string  `json:"mode"`
	ConfigSource string  `json:"config_source,omitempty"`
	TTL          uint32  `json:"dns_ttl_seconds,omitempty"`
	Age          uint64  `json:"http_age_seconds"`
	AgePresent   bool    `json:"age_header_present"`
	Lifetime     float64 `json:"cache_lifetime_seconds,omitempty"`
	ConfigSHA256 string  `json:"config_sha256,omitempty"`
	TCPMillis    float64 `json:"tcp_ms,omitempty"`
	TLSMillis    float64 `json:"tls_ms,omitempty"`
	TLSVersion   string  `json:"tls_version,omitempty"`
	ALPN         string  `json:"alpn,omitempty"`
	Verified     bool    `json:"hostname_and_chain_verified"`
	ECHAccepted  bool    `json:"ech_accepted"`
	HTTPStatus   int     `json:"http_status,omitempty"`
	Error        string  `json:"error,omitempty"`
	ECHRejected  bool    `json:"ech_rejected,omitempty"`
}

func probe(ip, mode string, c *cache) observation {
	o := observation{IP: ip, Mode: mode}
	start := time.Now()
	conn, err := (&net.Dialer{Timeout: 5 * time.Second}).DialContext(context.Background(), "tcp", net.JoinHostPort(ip, "443"))
	o.TCPMillis = float64(time.Since(start).Microseconds()) / 1000
	if err != nil {
		o.Error = safeError(err)
		return o
	}
	defer conn.Close()

	var config []byte
	if mode != "baseline" {
		r, source, err := c.get()
		if err != nil {
			o.Error = safeError(err)
			return o
		}
		config = append([]byte(nil), r.Config...)
		if mode == "invalid-config-control" {
			if len(config) < 7 {
				o.Error = "ECH config too short for control"
				return o
			}
			config[6] ^= 0xff
		}
		sum := sha256.Sum256(config)
		o.ConfigSHA256 = hex.EncodeToString(sum[:])
		o.ConfigSource = source
		o.TTL, o.Age, o.AgePresent = r.TTL, r.Age, r.AgePresent
		o.Lifetime = r.Lifetime.Seconds()
	}
	_ = conn.SetDeadline(time.Now().Add(8 * time.Second))
	t := tls.Client(conn, &tls.Config{
		ServerName:                     innerName,
		MinVersion:                     tls.VersionTLS13,
		NextProtos:                     []string{"http/1.1"},
		EncryptedClientHelloConfigList: config,
	})
	start = time.Now()
	err = t.Handshake()
	o.TLSMillis = float64(time.Since(start).Microseconds()) / 1000
	if err != nil {
		var rejected *tls.ECHRejectionError
		o.ECHRejected = errors.As(err, &rejected)
		o.Error = safeError(err)
		return o
	}
	state := t.ConnectionState()
	o.Verified = len(state.VerifiedChains) > 0
	o.ECHAccepted = state.ECHAccepted
	o.TLSVersion = tls.VersionName(state.Version)
	o.ALPN = state.NegotiatedProtocol
	if !o.Verified || (mode != "baseline" && !o.ECHAccepted) {
		o.Error = "strict verification or ECH acceptance failed"
		return o
	}
	path := "/"
	if innerName == "app-api.pixiv.net" {
		path = "/v2/search/autocomplete?word=cat"
	}
	_, err = fmt.Fprintf(t, "GET %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\nUser-Agent: ech-research/1.0\r\n\r\n", path, innerName)
	if err != nil {
		o.Error = safeError(err)
		return o
	}
	resp, err := http.ReadResponse(bufio.NewReader(t), &http.Request{Method: http.MethodGet})
	if err != nil {
		o.Error = safeError(err)
		return o
	}
	defer resp.Body.Close()
	o.HTTPStatus = resp.StatusCode
	return o
}

func offline() error {
	// Synthetic HTTPS answer: TTL=10 and HTTP Age=3, with an ECHConfigList.
	q := dnsQuery()
	b := append([]byte(nil), q...)
	b[2], b[3], b[6], b[7] = 0x81, 0x80, 0, 1
	b = append(b, 0xc0, 0x0c, 0, 65, 0, 1, 0, 0, 0, 10, 0, 11, 0, 1, 0, 0, 5, 0, 4, 0, 2, 0xfe, 0x0d)
	r, err := parseDNS(b, 3)
	if err != nil || r.TTL != 10 || r.Lifetime != 7*time.Second || len(r.Config) != 4 {
		return fmt.Errorf("TTL/Age parse failed: %v", err)
	}
	if _, err = parseDNS(b, 10); err == nil {
		return errors.New("expired DNS response accepted")
	}
	if _, err = parseDNS(b[:len(b)-1], 0); err == nil {
		return errors.New("truncated DNS response accepted")
	}
	if limited, err := applyCacheControl(r, []string{"max-age=5"}); err != nil || limited.Lifetime != 2*time.Second {
		return errors.New("HTTP max-age was not capped by Age")
	}
	if _, err := applyCacheControl(r, []string{"max-age=3"}); err == nil {
		return errors.New("expired HTTP response accepted")
	}
	now := time.Unix(100, 0)
	c := cache{fetch: func() (dnsResult, error) { return r, nil }, now: func() time.Time { return now }}
	if _, source, err := c.get(); err != nil || source != "resolver" {
		return errors.New("initial cache fetch failed")
	}
	now = now.Add(6 * time.Second)
	if _, source, err := c.get(); err != nil || source != "cache" {
		return errors.New("cache reuse failed")
	}
	now = now.Add(time.Second)
	if _, source, err := c.get(); err != nil || source != "resolver" {
		return errors.New("cache boundary expiry failed")
	}
	if c.queries != 2 || c.hits != 1 {
		return errors.New("cache counters incorrect")
	}
	now = now.Add(8 * time.Second)
	if _, source, err := c.get(); err != nil || source != "resolver" {
		return errors.New("cache expiry after time jump failed")
	}
	r, err = applyCacheControl(r, []string{"no-store"})
	if err != nil || !r.NoStore {
		return errors.New("no-store was not recognized")
	}
	c = cache{fetch: func() (dnsResult, error) { return r, nil }, now: func() time.Time { return now }}
	if _, _, err := c.get(); err != nil {
		return err
	}
	if _, source, err := c.get(); err != nil || source != "resolver" {
		return errors.New("no-store response was reused")
	}
	fmt.Println("offline: TTL 10 - Age 3 = 7s; reuse at 6s; refetch at 7s and after time jump; HTTP max-age/no-store and expired/truncated responses: PASS")
	return nil
}

func delayInbound(ctx context.Context, remote net.Conn, delay time.Duration, send func([]byte) (int, error)) {
	type chunk struct {
		at   time.Time
		data []byte
	}
	queue := make(chan chunk, 64)
	go func() {
		defer close(queue)
		buf := make([]byte, 65535)
		for {
			n, err := remote.Read(buf)
			if n > 0 {
				select {
				case queue <- chunk{time.Now().Add(delay), bytes.Clone(buf[:n])}:
				case <-ctx.Done():
					return
				}
			}
			if err != nil {
				return
			}
		}
	}()
	for c := range queue {
		if wait := time.Until(c.at); wait > 0 {
			select {
			case <-time.After(wait):
			case <-ctx.Done():
				return
			}
		}
		if _, err := send(c.data); err != nil {
			return
		}
	}
}

func delayedRoute(ctx context.Context, ip string, udp bool, delay time.Duration) (string, error) {
	target := net.JoinHostPort(ip, "443")
	dialer := net.Dialer{Timeout: 6 * time.Second}
	if !udp {
		listener, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			return "", err
		}
		context.AfterFunc(ctx, func() { listener.Close() })
		go func() {
			local, err := listener.Accept()
			listener.Close()
			if err != nil {
				return
			}
			defer local.Close()
			remote, err := dialer.DialContext(ctx, "tcp4", target)
			if err != nil {
				return
			}
			defer remote.Close()
			context.AfterFunc(ctx, func() { remote.Close(); local.Close() })
			go io.Copy(remote, local)
			delayInbound(ctx, remote, delay, local.Write)
		}()
		return strconv.Itoa(listener.Addr().(*net.TCPAddr).Port), nil
	}
	local, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		return "", err
	}
	remote, err := dialer.DialContext(ctx, "udp4", target)
	if err != nil {
		local.Close()
		return "", err
	}
	context.AfterFunc(ctx, func() { remote.Close(); local.Close() })
	go func() {
		buf := make([]byte, 65535)
		var peer *net.UDPAddr
		for {
			n, from, err := local.ReadFromUDP(buf)
			if err != nil {
				return
			}
			if peer == nil {
				peer = from
				go delayInbound(ctx, remote, delay, func(b []byte) (int, error) { return local.WriteToUDP(b, peer) })
			}
			if from.AddrPort() == peer.AddrPort() {
				if _, err := remote.Write(buf[:n]); err != nil {
					return
				}
			}
		}
	}()
	return strconv.Itoa(local.LocalAddr().(*net.UDPAddr).Port), nil
}
func nativeExperiment(experimental, project string) error {
	type nativeObservation struct {
		Mode         string          `json:"mode"`
		IP           string          `json:"ip"`
		Transfer     json.RawMessage `json:"transfer,omitempty"`
		DelayMS      *int            `json:"inbound_delay_ms,omitempty"`
		ConfigSource string          `json:"config_source,omitempty"`
		TTL          uint32          `json:"dns_ttl_seconds,omitempty"`
		Age          uint64          `json:"http_age_seconds"`
		AgePresent   bool            `json:"age_header_present"`
		Lifetime     float64         `json:"cache_lifetime_seconds,omitempty"`
		ConfigSHA256 string          `json:"config_sha256,omitempty"`
		Error        string          `json:"error,omitempty"`
	}
	c := cache{fetch: fetchDNS, now: time.Now}
	result := struct {
		Time         string              `json:"time_utc"`
		Resolver     string              `json:"resolver"`
		ConfigName   string              `json:"config_name"`
		InnerName    string              `json:"inner_name"`
		Observations []nativeObservation `json:"observations"`
		Queries      int                 `json:"dns_queries"`
		Hits         int                 `json:"cache_hits"`
	}{Time: time.Now().UTC().Format(time.RFC3339), Resolver: resolver, ConfigName: configName, InnerName: "app-api.pixiv.net"}

	run := func(ip, mode, binary string, delay *int) {
		o := nativeObservation{Mode: mode, IP: ip, DelayMS: delay}
		args := []string{mode, ip}
		if mode == "ech" || mode == "ech-default-trust" || mode == "invalid" {
			r, source, err := c.get()
			if err != nil {
				o.Error = safeError(err)
				result.Observations = append(result.Observations, o)
				return
			}
			config := append([]byte(nil), r.Config...)
			if mode == "invalid" {
				if len(config) < 7 {
					o.Error = "ECH config too short for control"
					result.Observations = append(result.Observations, o)
					return
				}
				config[6] ^= 0xff
			}
			sum := sha256.Sum256(config)
			o.ConfigSHA256 = hex.EncodeToString(sum[:])
			o.ConfigSource = source
			o.TTL, o.Age, o.AgePresent, o.Lifetime = r.TTL, r.Age, r.AgePresent, r.Lifetime.Seconds()
			args = append(args, base64.StdEncoding.EncodeToString(config))
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		command := exec.CommandContext(ctx, binary, args...)
		if delay != nil {
			port, err := delayedRoute(ctx, ip, mode == "h3", time.Duration(*delay)*time.Millisecond)
			if err != nil {
				o.Error = safeError(err)
				result.Observations = append(result.Observations, o)
				return
			}
			command.Env = append(os.Environ(), "ECH_LAB_PORT="+port)
		}
		if os.Getenv("ECH_DEBUG") == "1" {
			command.Stderr = os.Stderr
		}
		output, err := command.Output()
		if err != nil {
			o.Error = "native probe process failed: " + safeError(err)
		} else if !json.Valid(output) {
			o.Error = "native probe produced invalid JSON"
		} else {
			o.Transfer = json.RawMessage(output)
		}
		result.Observations = append(result.Observations, o)
	}
	for _, ip := range destinations {
		run(ip, "baseline", experimental, nil)
		run(ip, "ech", experimental, nil)
		run(ip, "ech-default-trust", experimental, nil)
		run(ip, "h3", project, nil)
	}
	run(destinations[0], "invalid", experimental, nil)
	if os.Getenv("ECH_DELAY") == "1" {
		for _, delay := range []int{0, 200, 600} {
			run(destinations[0], "ech", experimental, &delay)
			run(destinations[0], "h3", project, &delay)
			run(destinations[1], "h3", project, &delay)
			run(destinations[1], "ech", experimental, &delay)
		}
	}
	result.Queries, result.Hits = c.queries, c.hits
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(result)
}

func main() {
	mode := flag.String("mode", "offline", "offline, run, or native")
	host := flag.String("host", "www.pixiv.net", "www.pixiv.net or app-api.pixiv.net for Go probe")
	experimental := flag.String("experimental", "", "ECH-enabled native probe path")
	project := flag.String("project", "", "project native probe path")
	flag.Parse()
	if *host != "www.pixiv.net" && *host != "app-api.pixiv.net" {
		fmt.Fprintln(os.Stderr, "unsupported host")
		os.Exit(2)
	}
	innerName = *host
	if *mode == "native" {
		if *experimental == "" || *project == "" {
			fmt.Fprintln(os.Stderr, "native mode requires -experimental and -project")
			os.Exit(2)
		}
		if err := nativeExperiment(*experimental, *project); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	if *mode == "offline" {
		if err := offline(); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	if *mode != "run" {
		fmt.Fprintln(os.Stderr, "mode must be offline, run, or native")
		os.Exit(2)
	}
	c := cache{fetch: fetchDNS, now: time.Now}
	result := struct {
		Time         string        `json:"time_utc"`
		Resolver     string        `json:"resolver"`
		ConfigName   string        `json:"config_name"`
		InnerName    string        `json:"inner_name"`
		Observations []observation `json:"observations"`
		Queries      int           `json:"dns_queries"`
		Hits         int           `json:"cache_hits"`
	}{Time: time.Now().UTC().Format(time.RFC3339), Resolver: resolver, ConfigName: configName, InnerName: innerName}
	for _, ip := range destinations {
		result.Observations = append(result.Observations, probe(ip, "baseline", &c), probe(ip, "strict-ech", &c))
	}
	result.Observations = append(result.Observations, probe(destinations[0], "invalid-config-control", &c))
	result.Queries, result.Hits = c.queries, c.hits
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	if err := enc.Encode(result); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

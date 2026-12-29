package main

import (
	"bytes"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/binary"
	"encoding/pem"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"time"
)

func must(err error) {
	if err != nil {
		panic(err)
	}
}
func u16(b *bytes.Buffer, n int)      { must(binary.Write(b, binary.BigEndian, uint16(n))) }
func vec16(b *bytes.Buffer, v []byte) { u16(b, len(v)); _, err := b.Write(v); must(err) }

func echConfig(id byte) (tls.EncryptedClientHelloKey, string) {
	key, err := ecdh.X25519().GenerateKey(rand.Reader)
	must(err)
	var body bytes.Buffer
	body.WriteByte(id)
	u16(&body, 0x20)
	vec16(&body, key.PublicKey().Bytes())
	var suites bytes.Buffer
	u16(&suites, 1)
	u16(&suites, 1)
	vec16(&body, suites.Bytes())
	body.WriteByte(0)
	body.WriteByte(byte(len("public.test")))
	body.WriteString("public.test")
	u16(&body, 0)
	var config, list bytes.Buffer
	u16(&config, 0xfe0d)
	vec16(&config, body.Bytes())
	vec16(&list, config.Bytes())
	return tls.EncryptedClientHelloKey{Config: config.Bytes(), PrivateKey: key.Bytes(), SendAsRetry: true}, base64.StdEncoding.EncodeToString(list.Bytes())
}

func main() {
	if len(os.Args) != 3 {
		panic("usage: server CLIENT TEMP_DIR")
	}
	switch os.Getenv("ECH_CASE") {
	case "", "untrusted", "expired", "wrong-host", "wrong-ech", "keepalive", "fresh", "resumption":
	default:
		panic("unknown ECH_CASE")
	}
	now := time.Now()
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	must(err)
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "ECH fixture root"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature}
	caDER, err := x509.CreateCertificate(rand.Reader, ca, ca, &caKey.PublicKey, caKey)
	must(err)
	ca, err = x509.ParseCertificate(caDER)
	must(err)
	caFile := filepath.Join(os.Args[2], "ca.pem")
	must(os.WriteFile(caFile, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER}), 0600))
	cert := func(name string, expired bool) tls.Certificate {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		must(err)
		leaf := &x509.Certificate{SerialNumber: big.NewInt(now.UnixNano()), DNSNames: []string{name}, NotBefore: now.Add(-2 * time.Hour), NotAfter: now.Add(time.Hour), ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, KeyUsage: x509.KeyUsageDigitalSignature}
		if expired {
			leaf.NotAfter = now.Add(-time.Hour)
		}
		der, err := x509.CreateCertificate(rand.Reader, leaf, ca, &key.PublicKey, caKey)
		must(err)
		return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
	}
	good, expired, wrong := cert("inner.test", false), cert("inner.test", true), cert("wrong.test", false)
	public := cert("public.test", false)
	echKey, config := echConfig(1)
	_, wrongConfig := echConfig(2)
	for _, tc := range []struct {
		name   string
		cert   tls.Certificate
		config string
	}{
		{"untrusted", good, config}, {"expired", expired, config}, {"wrong-host", wrong, config}, {"wrong-ech", good, wrongConfig}, {"keepalive", good, config}, {"fresh", good, config}, {"resumption", good, config},
	} {
		if selected := os.Getenv("ECH_CASE"); selected != "" && selected != tc.name || selected == "" && tc.name == "resumption" {
			continue
		}
		type observation struct {
			state  tls.ConnectionState
			remote string
		}
		observations := make(chan observation, 2)
		listener, err := net.Listen("tcp", "127.0.0.1:0")
		must(err)
		cfg := &tls.Config{MinVersion: tls.VersionTLS13, MaxVersion: tls.VersionTLS13, Certificates: []tls.Certificate{tc.cert, public}, EncryptedClientHelloKeys: []tls.EncryptedClientHelloKey{echKey}}
		srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			observations <- observation{*r.TLS, r.RemoteAddr}
			_, _ = w.Write([]byte("ok"))
		}), ErrorLog: nil}
		go func() { _ = srv.Serve(tls.NewListener(listener, cfg)) }()
		port := strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)
		cmd := exec.Command(os.Args[1], tc.name, port, tc.config, caFile)
		cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
		cmd.Env = append(os.Environ(), "SSLKEYLOGFILE=", "CURL_CA_BUNDLE=", "SSL_CERT_FILE=", "SSL_CERT_DIR=")
		err = cmd.Run()
		must(srv.Close())
		if err != nil {
			panic(fmt.Errorf("%s: %w", tc.name, err))
		}
		if tc.name == "keepalive" || tc.name == "fresh" || tc.name == "resumption" {
			first, second := <-observations, <-observations
			same := first.remote == second.remote
			if !first.state.ECHAccepted || !second.state.ECHAccepted || first.state.DidResume ||
				(tc.name == "resumption" && (!second.state.DidResume || same)) ||
				(tc.name == "keepalive" && (second.state.DidResume || !same)) ||
				(tc.name == "fresh" && (second.state.DidResume || same)) ||
				first.state.ServerName != "inner.test" || second.state.ServerName != "inner.test" {
				panic(fmt.Sprintf("unexpected server TLS states: first=%+v second=%+v", first, second))
			}
			fmt.Printf("server confirmed %s with ECH\n", tc.name)
		} else {
			select {
			case state := <-observations:
				panic(fmt.Sprintf("%s unexpectedly reached HTTP: %+v", tc.name, state))
			default:
			}
		}
	}
}

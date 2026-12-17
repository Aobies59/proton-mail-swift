package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"os"
	"strings"
	"testing"

	"github.com/ProtonMail/gopenpgp/v2/crypto"
	"github.com/ProtonMail/gopenpgp/v2/helper"
)

func call(t *testing.T, m string, args any) any {
	t.Helper()
	b, _ := json.Marshal(args)
	r, err := safeDispatch(m, b)
	if err != nil {
		t.Fatalf("%s: %v", m, err)
	}
	// Round-trip through JSON like the Swift side does.
	out, _ := json.Marshal(r)
	var v any
	_ = json.Unmarshal(out, &v)
	return v
}

func TestRoundTrip(t *testing.T) {
	salt := base64.StdEncoding.EncodeToString([]byte("0123456789abcdef"))
	pass := call(t, "keyPassphrase", map[string]string{"Password": "hunter2", "Salt": salt}).(string)
	raw, _ := base64.StdEncoding.DecodeString(pass)
	if len(raw) != 31 {
		t.Fatalf("passphrase length %d", len(raw))
	}

	userKey, err := helper.GenerateKey("u", "u@x.test", raw, "x25519", 0)
	if err != nil {
		t.Fatal(err)
	}
	// Address key protected by a token encrypted to the user key (modern accounts).
	token := []byte("address-key-token-secret")
	addrKey, _ := helper.GenerateKey("a", "a@x.test", token, "x25519", 0)
	uk, _ := crypto.NewKeyFromArmored(userKey)
	upub, _ := uk.ToPublic()
	ukr, _ := crypto.NewKeyRing(upub)
	encTok, err := ukr.Encrypt(crypto.NewPlainMessage(token), nil)
	if err != nil {
		t.Fatal(err)
	}
	armTok, _ := encTok.GetArmored()

	res := call(t, "unlock", map[string]any{
		"UserKeys":    []map[string]any{{"ID": "uk1", "PrivateKey": userKey}},
		"Passphrases": map[string]string{"uk1": pass},
		"Addresses": []map[string]any{{"ID": "addr1", "Keys": []map[string]any{
			{"ID": "ak1", "PrivateKey": addrKey, "Token": armTok}}}},
	}).(map[string]any)
	if len(res["addresses"].([]any)) != 1 {
		t.Fatalf("address not unlocked: %v", res)
	}

	body := "<p>Hello ✓</p>"
	arm := call(t, "encryptBody", map[string]string{"AddressID": "addr1", "Body": body}).(string)
	dec := call(t, "decryptMessage", map[string]string{"AddressID": "addr1", "Body": arm, "MIMEType": "text/html"}).(map[string]any)
	if dec["html"] != body {
		t.Fatalf("body mismatch: %v", dec)
	}

	data := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte("abc"), 1000))
	att := call(t, "encryptAttachment", map[string]string{"AddressID": "addr1", "Filename": "f.txt", "Data": data}).(map[string]any)
	back := call(t, "decryptAttachment", map[string]string{"AddressID": "addr1", "KeyPackets": att["keyPackets"].(string), "Data": att["dataPacket"].(string)})
	if back != data {
		t.Fatal("attachment mismatch")
	}

	// Recipient with their own key: must be able to decrypt body + attachment from the package.
	recPriv, _ := helper.GenerateKey("r", "r@proton.test", []byte("rp"), "x25519", 0)
	rk, _ := crypto.NewKeyFromArmored(recPriv)
	recPub, _ := rk.GetArmoredPublicKey()
	pk := call(t, "buildPackages", map[string]any{
		"AddressID": "addr1", "Body": body, "MIMEType": "text/html",
		"Recipients": []map[string]any{
			{"Email": "r@proton.test", "Internal": true, "PublicKeys": []string{recPub}},
			{"Email": "ext@gmail.test", "Internal": false},
		},
		"Attachments": []map[string]string{{"ID": "att1", "KeyPackets": att["keyPackets"].(string)}},
	}).([]any)
	p := pk[0].(map[string]any)
	if int(p["Type"].(float64)) != 5 {
		t.Fatalf("package type %v", p["Type"])
	}
	addrs := p["Addresses"].(map[string]any)
	rec := addrs["r@proton.test"].(map[string]any)
	unl, _ := rk.Unlock([]byte("rp"))
	rkr, _ := crypto.NewKeyRing(unl)
	kp, _ := base64.StdEncoding.DecodeString(rec["BodyKeyPacket"].(string))
	dp, _ := base64.StdEncoding.DecodeString(p["Body"].(string))
	msg, err := rkr.Decrypt(crypto.NewPGPSplitMessage(kp, dp).GetPGPMessage(), nil, 0)
	if err != nil || msg.GetString() != body {
		t.Fatalf("recipient decrypt: %v", err)
	}
	akp, _ := base64.StdEncoding.DecodeString(rec["AttachmentKeyPackets"].(map[string]any)["att1"].(string))
	if _, err := rkr.DecryptSessionKey(akp); err != nil {
		t.Fatalf("recipient attachment key: %v", err)
	}
	if p["BodyKey"] == nil || p["AttachmentKeys"] == nil {
		t.Fatal("clear recipient needs BodyKey + AttachmentKeys")
	}
}

func TestMIME(t *testing.T) {
	raw := strings.ReplaceAll(`Content-Type: multipart/mixed; boundary="b1"

--b1
Content-Type: multipart/alternative; boundary="b2"

--b2
Content-Type: text/plain; charset=iso-8859-1
Content-Transfer-Encoding: quoted-printable

Caf=E9
--b2
Content-Type: text/html; charset=utf-8

<b>Café</b> <img src="cid:img1">
--b2--
--b1
Content-Type: image/png; name="dot.png"
Content-Disposition: inline; filename="dot.png"
Content-ID: <img1>
Content-Transfer-Encoding: base64

iVBORw0KGgo=
--b1
Content-Type: application/pdf; name="=?utf-8?q?r=C3=A9sum=C3=A9.pdf?="
Content-Disposition: attachment; filename="=?utf-8?q?r=C3=A9sum=C3=A9.pdf?="
Content-Transfer-Encoding: base64

JVBERi0=
--b1--
`, "\n", "\r\n")
	r, err := parseMIME([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(r.Text) != "Café" || !strings.Contains(r.HTML, "<b>Café</b>") {
		t.Fatalf("bodies: %q %q", r.Text, r.HTML)
	}
	if len(r.Attachments) != 2 || r.Attachments[0].ContentID != "img1" || !r.Attachments[0].Inline || r.Attachments[1].Name != "résumé.pdf" {
		t.Fatalf("attachments: %+v", r.Attachments)
	}
}

// Live check that SRP accepts Proton's real signed modulus (no credentials sent).
func TestSRPAgainstLiveModulus(t *testing.T) {
	if os.Getenv("LIVE") == "" {
		t.Skip("set LIVE=1")
	}
	req, _ := http.NewRequest("POST", "https://mail.proton.me/api/core/v4/auth/info", strings.NewReader(`{"Username":"probeuser123xyz"}`))
	req.Header.Set("x-pm-appversion", "Other")
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var info struct {
		Version                           int
		Modulus, ServerEphemeral, Salt string
	}
	_ = json.NewDecoder(resp.Body).Decode(&info)
	r := call(t, "srpProofs", map[string]any{"Username": "probeuser123xyz", "Password": "x", "Version": info.Version,
		"Salt": info.Salt, "Modulus": info.Modulus, "ServerEphemeral": info.ServerEphemeral}).(map[string]any)
	if r["clientProof"] == "" {
		t.Fatal("no proof")
	}
	t.Logf("version %d, proofs ok", info.Version)
}

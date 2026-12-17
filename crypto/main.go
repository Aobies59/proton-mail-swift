// Package main is the crypto core of the Swift Proton Mail client.
//
// It is compiled as a C static library (go build -buildmode=c-archive) and
// exposes a single JSON-in / JSON-out entry point, PMCall, so the Swift side
// never has to deal with Go types. It wraps Proton's own open-source libraries:
//   - go-srp    : SRP-6a login proofs and bcrypt key-passphrase derivation
//   - gopenpgp  : OpenPGP key unlocking, message / attachment decryption,
//                 encryption and the per-recipient "send packages".
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"runtime/debug"
	"sync"
	"unsafe"

	"github.com/ProtonMail/gopenpgp/v2/crypto"
	srp "github.com/ProtonMail/go-srp"
)

var (
	mu      sync.Mutex
	userKR  *crypto.KeyRing
	addrKRs = map[string]*crypto.KeyRing{}
)

//export PMCall
func PMCall(method *C.char, args *C.char) *C.char {
	m := C.GoString(method)
	a := []byte(C.GoString(args))
	var out []byte
	res, err := safeDispatch(m, a)
	if err != nil {
		out, _ = json.Marshal(map[string]any{"error": err.Error()})
	} else {
		out, _ = json.Marshal(map[string]any{"result": res})
	}
	return C.CString(string(out))
}

//export PMFree
func PMFree(p *C.char) { C.free(unsafe.Pointer(p)) }

func main() {}

func safeDispatch(method string, args []byte) (res any, err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("crypto panic in %s: %v\n%s", method, r, debug.Stack())
		}
	}()
	switch method {
	case "srpProofs":
		return srpProofs(args)
	case "keyPassphrase":
		return keyPassphrase(args)
	case "unlock":
		return unlock(args)
	case "lock":
		mu.Lock()
		defer mu.Unlock()
		if userKR != nil {
			userKR.ClearPrivateParams()
		}
		for _, kr := range addrKRs {
			kr.ClearPrivateParams()
		}
		userKR = nil
		addrKRs = map[string]*crypto.KeyRing{}
		return true, nil
	case "decryptMessage":
		return decryptMessage(args)
	case "decryptAttachment":
		return decryptAttachment(args)
	case "encryptBody":
		return encryptBody(args)
	case "encryptAttachment":
		return encryptAttachment(args)
	case "buildPackages":
		return buildPackages(args)
	case "decryptContactCard":
		return decryptContactCard(args)
	}
	return nil, fmt.Errorf("unknown method %q", method)
}

// ---------------------------------------------------------------- SRP / auth

func srpProofs(args []byte) (any, error) {
	var in struct {
		Username, Password, Salt, Modulus, ServerEphemeral string
		Version                                           int
	}
	if err := json.Unmarshal(args, &in); err != nil {
		return nil, err
	}
	auth, err := srp.NewAuth(in.Version, in.Username, []byte(in.Password), in.Salt, in.Modulus, in.ServerEphemeral)
	if err != nil {
		return nil, err
	}
	proofs, err := auth.GenerateProofs(2048)
	if err != nil {
		return nil, err
	}
	b := base64.StdEncoding.EncodeToString
	return map[string]string{
		"clientEphemeral":     b(proofs.ClientEphemeral),
		"clientProof":         b(proofs.ClientProof),
		"expectedServerProof": b(proofs.ExpectedServerProof),
	}, nil
}

// keyPassphrase derives the "salted key passphrase" that unlocks the user key:
// bcrypt(mailboxPassword, keySalt) without the "$2y$10$" + salt prefix.
func keyPassphrase(args []byte) (any, error) {
	var in struct{ Password, Salt string }
	if err := json.Unmarshal(args, &in); err != nil {
		return nil, err
	}
	if in.Salt == "" {
		return base64.StdEncoding.EncodeToString([]byte(in.Password)), nil
	}
	salt, err := base64.StdEncoding.DecodeString(in.Salt)
	if err != nil {
		return nil, err
	}
	hash, err := srp.MailboxPassword([]byte(in.Password), salt)
	if err != nil {
		return nil, err
	}
	return base64.StdEncoding.EncodeToString(hash[len(hash)-31:]), nil
}

// ---------------------------------------------------------------- keys

type keyIn struct {
	ID, PrivateKey, Token, Signature string
	Active                           int
}

func unlock(args []byte) (any, error) {
	var in struct {
		UserKeys    []keyIn
		Passphrases map[string]string // user key ID -> base64 passphrase
		Addresses   []struct {
			ID   string
			Keys []keyIn
		}
	}
	if err := json.Unmarshal(args, &in); err != nil {
		return nil, err
	}
	mu.Lock()
	defer mu.Unlock()

	ukr, err := crypto.NewKeyRing(nil)
	if err != nil {
		return nil, err
	}
	var fallbackPass []byte
	for _, k := range in.UserKeys {
		pb64, ok := in.Passphrases[k.ID]
		if !ok {
			continue
		}
		pass, _ := base64.StdEncoding.DecodeString(pb64)
		if fallbackPass == nil {
			fallbackPass = pass
		}
		key, err := crypto.NewKeyFromArmored(k.PrivateKey)
		if err != nil {
			continue
		}
		unlocked, err := key.Unlock(pass)
		if err != nil {
			continue
		}
		_ = ukr.AddKey(unlocked)
	}
	if ukr.CountEntities() == 0 {
		return nil, errors.New("could not unlock any user key: wrong mailbox password?")
	}

	akrs := map[string]*crypto.KeyRing{}
	unlockedAddrs := []string{}
	for _, a := range in.Addresses {
		kr, _ := crypto.NewKeyRing(nil)
		for _, k := range a.Keys {
			key, err := crypto.NewKeyFromArmored(k.PrivateKey)
			if err != nil {
				continue
			}
			pass := fallbackPass
			if k.Token != "" {
				enc, err := crypto.NewPGPMessageFromArmored(k.Token)
				if err != nil {
					continue
				}
				dec, err := ukr.Decrypt(enc, nil, 0)
				if err != nil {
					continue
				}
				if k.Signature != "" {
					if sig, err := crypto.NewPGPSignatureFromArmored(k.Signature); err == nil {
						_ = ukr.VerifyDetached(dec, sig, crypto.GetUnixTime()) // informational
					}
				}
				pass = dec.GetBinary()
			}
			unlocked, err := key.Unlock(pass)
			if err != nil {
				continue
			}
			_ = kr.AddKey(unlocked)
		}
		if kr.CountEntities() > 0 {
			akrs[a.ID] = kr
			unlockedAddrs = append(unlockedAddrs, a.ID)
		}
	}
	userKR = ukr
	addrKRs = akrs
	return map[string]any{"addresses": unlockedAddrs}, nil
}

func keyringFor(addressID string) (*crypto.KeyRing, error) {
	mu.Lock()
	defer mu.Unlock()
	if kr, ok := addrKRs[addressID]; ok {
		return kr, nil
	}
	return nil, fmt.Errorf("no unlocked key for address %s", addressID)
}

// allKeyrings returns the address keyring first, then every other one as a
// fallback (messages are sometimes encrypted to another address of the user).
func allKeyrings(addressID string) []*crypto.KeyRing {
	mu.Lock()
	defer mu.Unlock()
	out := []*crypto.KeyRing{}
	if kr, ok := addrKRs[addressID]; ok {
		out = append(out, kr)
	}
	for id, kr := range addrKRs {
		if id != addressID {
			out = append(out, kr)
		}
	}
	if userKR != nil {
		out = append(out, userKR)
	}
	return out
}

// ---------------------------------------------------------------- decrypt

func decryptMessage(args []byte) (any, error) {
	var in struct{ AddressID, Body, MIMEType string }
	if err := json.Unmarshal(args, &in); err != nil {
		return nil, err
	}
	msg, err := crypto.NewPGPMessageFromArmored(in.Body)
	if err != nil {
		return nil, err
	}
	var plain *crypto.PlainMessage
	var lastErr error
	for _, kr := range allKeyrings(in.AddressID) {
		plain, lastErr = kr.Decrypt(msg, nil, 0)
		if lastErr == nil {
			break
		}
	}
	if plain == nil {
		return nil, fmt.Errorf("decrypt failed: %v", lastErr)
	}
	data := plain.GetBinary()
	if in.MIMEType == "multipart/mixed" {
		return parseMIME(data)
	}
	out := &mimeResult{Attachments: []mimeAttachment{}}
	if in.MIMEType == "text/plain" {
		out.Text = string(data)
	} else {
		out.HTML = string(data)
	}
	return out, nil
}

func decryptAttachment(args []byte) (any, error) {
	var in struct{ AddressID, KeyPackets, Data string }
	if err := json.Unmarshal(args, &in); err != nil {
		return nil, err
	}
	kp, err := base64.StdEncoding.DecodeString(in.KeyPackets)
	if err != nil {
		return nil, err
	}
	data, err := base64.StdEncoding.DecodeString(in.Data)
	if err != nil {
		return nil, err
	}
	sk, err := sessionKey(in.AddressID, kp)
	if err != nil {
		return nil, err
	}
	plain, err := sk.Decrypt(data)
	if err != nil {
		return nil, err
	}
	return base64.StdEncoding.EncodeToString(plain.GetBinary()), nil
}

func sessionKey(addressID string, keyPackets []byte) (*crypto.SessionKey, error) {
	var lastErr error
	for _, kr := range allKeyrings(addressID) {
		sk, err := kr.DecryptSessionKey(keyPackets)
		if err == nil {
			return sk, nil
		}
		lastErr = err
	}
	return nil, fmt.Errorf("cannot decrypt session key: %v", lastErr)
}

// Contact cards: type 0 clear, 1 encrypted, 2 signed, 3 encrypted+signed.
func decryptContactCard(args []byte) (any, error) {
	var in struct {
		Type int
		Data string
	}
	if err := json.Unmarshal(args, &in); err != nil {
		return nil, err
	}
	if in.Type&1 == 0 {
		return in.Data, nil
	}
	mu.Lock()
	kr := userKR
	mu.Unlock()
	if kr == nil {
		return nil, errors.New("locked")
	}
	msg, err := crypto.NewPGPMessageFromArmored(in.Data)
	if err != nil {
		return nil, err
	}
	plain, err := kr.Decrypt(msg, nil, 0)
	if err != nil {
		return nil, err
	}
	return plain.GetString(), nil
}

// ---------------------------------------------------------------- encrypt

// encryptBody encrypts and signs a draft body to the sender address key.
func encryptBody(args []byte) (any, error) {
	var in struct{ AddressID, Body string }
	if err := json.Unmarshal(args, &in); err != nil {
		return nil, err
	}
	kr, err := keyringFor(in.AddressID)
	if err != nil {
		return nil, err
	}
	enc, err := kr.Encrypt(crypto.NewPlainMessageFromString(in.Body), kr)
	if err != nil {
		return nil, err
	}
	return enc.GetArmored()
}

func encryptAttachment(args []byte) (any, error) {
	var in struct{ AddressID, Filename, Data string }
	if err := json.Unmarshal(args, &in); err != nil {
		return nil, err
	}
	kr, err := keyringFor(in.AddressID)
	if err != nil {
		return nil, err
	}
	data, err := base64.StdEncoding.DecodeString(in.Data)
	if err != nil {
		return nil, err
	}
	plain := crypto.NewPlainMessageFromFile(data, in.Filename, uint32(crypto.GetUnixTime()))
	split, err := kr.EncryptAttachment(plain, in.Filename)
	if err != nil {
		return nil, err
	}
	sig, err := kr.SignDetached(plain)
	if err != nil {
		return nil, err
	}
	b := base64.StdEncoding.EncodeToString
	return map[string]string{
		"keyPackets": b(split.GetBinaryKeyPacket()),
		"dataPacket": b(split.GetBinaryDataPacket()),
		"signature":  b(sig.GetBinary()),
	}, nil
}

// Encryption schemes and signature types used by the send endpoint.
const (
	schemeInternal = 1
	schemeClear    = 4
	sigNone        = 0
	sigDetached    = 1
)

type pkgSessionKey struct {
	Key       string
	Algorithm string
}

type pkgRecipient struct {
	Type                 int
	Signature            int
	BodyKeyPacket        string            `json:",omitempty"`
	AttachmentKeyPackets map[string]string `json:",omitempty"`
}

type pkg struct {
	Addresses      map[string]*pkgRecipient
	MIMEType       string
	Type           int
	Body           string
	BodyKey        *pkgSessionKey            `json:",omitempty"`
	AttachmentKeys map[string]*pkgSessionKey `json:",omitempty"`
}

// buildPackages produces the "Packages" array for POST /mail/v4/messages/{id}.
// Proton recipients get the session keys encrypted to their public key;
// everybody else receives the message in clear over TLS, as on the web client
// without a password-protected message.
func buildPackages(args []byte) (any, error) {
	var in struct {
		AddressID, Body, MIMEType string
		Recipients                []struct {
			Email      string
			Internal   bool
			PublicKeys []string
		}
		Attachments []struct{ ID, KeyPackets string }
	}
	if err := json.Unmarshal(args, &in); err != nil {
		return nil, err
	}
	kr, err := keyringFor(in.AddressID)
	if err != nil {
		return nil, err
	}
	if in.MIMEType == "" {
		in.MIMEType = "text/html"
	}
	enc, err := kr.Encrypt(crypto.NewPlainMessageFromString(in.Body), kr)
	if err != nil {
		return nil, err
	}
	split, err := enc.SplitMessage()
	if err != nil {
		return nil, err
	}
	bodyKey, err := kr.DecryptSessionKey(split.GetBinaryKeyPacket())
	if err != nil {
		return nil, err
	}
	attKeys := map[string]*crypto.SessionKey{}
	for _, a := range in.Attachments {
		kp, err := base64.StdEncoding.DecodeString(a.KeyPackets)
		if err != nil {
			return nil, err
		}
		sk, err := kr.DecryptSessionKey(kp)
		if err != nil {
			return nil, fmt.Errorf("attachment %s: %v", a.ID, err)
		}
		attKeys[a.ID] = sk
	}
	b64 := base64.StdEncoding.EncodeToString
	p := &pkg{
		Addresses: map[string]*pkgRecipient{},
		MIMEType:  in.MIMEType,
		Body:      b64(split.GetBinaryDataPacket()),
	}
	for _, r := range in.Recipients {
		var recKR *crypto.KeyRing
		if r.Internal {
			recKR, _ = crypto.NewKeyRing(nil)
			for _, armored := range r.PublicKeys {
				k, err := crypto.NewKeyFromArmored(armored)
				if err == nil && k.CanEncrypt() {
					_ = recKR.AddKey(k)
					break
				}
			}
			if recKR.CountEntities() == 0 {
				recKR = nil
			}
		}
		if recKR != nil {
			encKey, err := recKR.EncryptSessionKey(bodyKey)
			if err != nil {
				return nil, err
			}
			rec := &pkgRecipient{Type: schemeInternal, Signature: sigDetached, BodyKeyPacket: b64(encKey)}
			if len(attKeys) > 0 {
				rec.AttachmentKeyPackets = map[string]string{}
				for id, sk := range attKeys {
					ek, err := recKR.EncryptSessionKey(sk)
					if err != nil {
						return nil, err
					}
					rec.AttachmentKeyPackets[id] = b64(ek)
				}
			}
			p.Addresses[r.Email] = rec
			p.Type |= schemeInternal
		} else {
			p.Addresses[r.Email] = &pkgRecipient{Type: schemeClear, Signature: sigNone}
			p.Type |= schemeClear
			p.BodyKey = &pkgSessionKey{Key: b64(bodyKey.Key), Algorithm: bodyKey.Algo}
			if len(attKeys) > 0 {
				p.AttachmentKeys = map[string]*pkgSessionKey{}
				for id, sk := range attKeys {
					p.AttachmentKeys[id] = &pkgSessionKey{Key: b64(sk.Key), Algorithm: sk.Algo}
				}
			}
		}
	}
	return []*pkg{p}, nil
}

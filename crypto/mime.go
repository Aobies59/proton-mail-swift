package main

import (
	"bytes"
	"encoding/base64"
	"io"
	"mime"
	"mime/multipart"
	"mime/quotedprintable"
	"net/mail"
	"net/textproto"
	"strings"

	"golang.org/x/text/encoding/htmlindex"
)

type mimeAttachment struct {
	Name      string `json:"name"`
	MIMEType  string `json:"mimeType"`
	ContentID string `json:"contentID"`
	Inline    bool   `json:"inline"`
	Data      string `json:"data"` // base64
}

type mimeResult struct {
	HTML        string           `json:"html"`
	Text        string           `json:"text"`
	Attachments []mimeAttachment `json:"attachments"`
}

// parseMIME walks a decrypted PGP/MIME entity and returns its best HTML and
// plain-text bodies plus every attachment (inline images included).
func parseMIME(raw []byte) (*mimeResult, error) {
	res := &mimeResult{Attachments: []mimeAttachment{}}
	msg, err := mail.ReadMessage(bytes.NewReader(raw))
	if err != nil {
		res.Text = string(raw)
		return res, nil
	}
	walk(textproto.MIMEHeader(msg.Header), msg.Body, res, 0)
	return res, nil
}

var wordDecoder = &mime.WordDecoder{CharsetReader: charsetReader}

func charsetReader(charset string, input io.Reader) (io.Reader, error) {
	enc, err := htmlindex.Get(charset)
	if err != nil {
		return input, nil
	}
	return enc.NewDecoder().Reader(input), nil
}

func walk(h textproto.MIMEHeader, body io.Reader, res *mimeResult, depth int) {
	if depth > 20 {
		return
	}
	ct := h.Get("Content-Type")
	if ct == "" {
		ct = "text/plain; charset=utf-8"
	}
	mediaType, params, err := mime.ParseMediaType(ct)
	if err != nil {
		mediaType = "text/plain"
		params = map[string]string{}
	}
	if strings.HasPrefix(mediaType, "multipart/") {
		mr := multipart.NewReader(body, params["boundary"])
		for {
			part, err := mr.NextRawPart()
			if err != nil {
				break
			}
			walk(part.Header, part, res, depth+1)
		}
		return
	}
	data := decodeTransfer(h.Get("Content-Transfer-Encoding"), body)

	disp, dparams, _ := mime.ParseMediaType(h.Get("Content-Disposition"))
	name := dparams["filename"]
	if name == "" {
		name = params["name"]
	}
	if dec, err := wordDecoder.DecodeHeader(name); err == nil {
		name = dec
	}
	cid := strings.Trim(h.Get("Content-ID"), "<> ")
	isAttachment := disp == "attachment" || (name != "" && !strings.HasPrefix(mediaType, "text/")) ||
		(!strings.HasPrefix(mediaType, "text/") && mediaType != "message/rfc822")

	if !isAttachment && (mediaType == "text/html" || mediaType == "text/plain") {
		text := toUTF8(data, params["charset"])
		if mediaType == "text/html" {
			if res.HTML == "" {
				res.HTML = text
			} else {
				res.HTML += "<hr>" + text
			}
		} else {
			if res.Text == "" {
				res.Text = text
			} else {
				res.Text += "\n\n" + text
			}
		}
		return
	}
	if name == "" {
		name = "attachment"
		if exts, _ := mime.ExtensionsByType(mediaType); len(exts) > 0 {
			name += exts[0]
		}
	}
	res.Attachments = append(res.Attachments, mimeAttachment{
		Name:      name,
		MIMEType:  mediaType,
		ContentID: cid,
		Inline:    disp == "inline" || (disp == "" && cid != ""),
		Data:      base64.StdEncoding.EncodeToString(data),
	})
}

func decodeTransfer(cte string, r io.Reader) []byte {
	switch strings.ToLower(strings.TrimSpace(cte)) {
	case "base64":
		raw, _ := io.ReadAll(r)
		clean := strings.Map(func(c rune) rune {
			if c == '\r' || c == '\n' || c == ' ' || c == '\t' {
				return -1
			}
			return c
		}, string(raw))
		out, err := base64.StdEncoding.DecodeString(clean)
		if err != nil {
			out, _ = base64.RawStdEncoding.DecodeString(strings.TrimRight(clean, "="))
		}
		return out
	case "quoted-printable":
		out, err := io.ReadAll(quotedprintable.NewReader(r))
		if err != nil {
			return out
		}
		return out
	default:
		out, _ := io.ReadAll(r)
		return out
	}
}

func toUTF8(data []byte, charset string) string {
	cs := strings.ToLower(charset)
	if cs == "" || cs == "utf-8" || cs == "utf8" || cs == "us-ascii" {
		return string(data)
	}
	enc, err := htmlindex.Get(cs)
	if err != nil {
		return string(data)
	}
	out, err := enc.NewDecoder().Bytes(data)
	if err != nil {
		return string(data)
	}
	return string(out)
}

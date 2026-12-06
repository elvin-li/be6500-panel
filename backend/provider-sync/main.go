// Prepare ShellCrash configuration in a private staging directory. Live files are
// installed by the shell wrapper only after the running core validates the result.
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"

	"gopkg.in/yaml.v3"
)

type node = yaml.Node
type catalog struct {
	names []string
	urls  map[string]string
}

func fail(msg string) { panic(errors.New(msg)) }
func check(err error, msg string) {
	if err != nil {
		fail(msg)
	}
}
func read(p string) []byte {
	d, e := os.ReadFile(p)
	check(e, "读取失败 "+filepath.Base(p))
	return d
}
func write(p string, b []byte) { check(os.WriteFile(p, b, 0600), "写入暂存文件失败") }
func field(n *node, k string) *node {
	if n != nil && n.Kind == yaml.MappingNode {
		for i := 0; i < len(n.Content); i += 2 {
			if n.Content[i].Value == k {
				return n.Content[i+1]
			}
		}
	}
	return nil
}
func val(n *node, k string) string {
	if v := field(n, k); v != nil {
		return v.Value
	}
	return ""
}
func str(s string) *node { return &node{Kind: yaml.ScalarNode, Tag: "!!str", Value: s} }
func set(n *node, k string, v *node) {
	if x := field(n, k); x != nil {
		*x = *v
	} else {
		n.Content = append(n.Content, str(k), v)
	}
}
func parse(b []byte) *node {
	var doc node
	check(yaml.Unmarshal(b, &doc), "YAML 无法解析")
	if len(doc.Content) != 1 {
		fail("YAML 文档为空")
	}
	return doc.Content[0]
}

func cloneNode(n *node) *node {
	c := *n
	if len(n.Content) > 0 {
		c.Content = make([]*node, len(n.Content))
		for i, ch := range n.Content {
			c.Content[i] = cloneNode(ch)
		}
	}
	return &c
}

var yamlEscape = regexp.MustCompile(`\\(?:\\|U[0-9A-Fa-f]{8})`)

func encode(n *node) []byte {
	var b bytes.Buffer
	enc := yaml.NewEncoder(&b)
	enc.SetIndent(2)
	check(enc.Encode(n), "YAML 编码失败")
	check(enc.Close(), "YAML 编码失败")
	// The encoder escapes non-BMP labels. ShellCrash also searches group names as UTF-8 text.
	return yamlEscape.ReplaceAllFunc(b.Bytes(), func(m []byte) []byte {
		if len(m) == 10 {
			r, e := strconv.ParseUint(string(m[2:]), 16, 32)
			if e == nil && r > 0xffff && r <= 0x10ffff {
				var u [4]byte
				return u[:utf8.EncodeRune(u[:], rune(r))]
			}
		}
		return m
	})
}

var nameRE = regexp.MustCompile("^[a-zA-Z0-9_-]{1,32}$")

func sources(b []byte) catalog {
	c := catalog{urls: map[string]string{}}
	for len(b) > 0 {
		var line []byte
		if nl := bytes.IndexByte(b, '\n'); nl >= 0 {
			line, b = b[:nl], b[nl+1:]
		} else {
			line, b = b, nil
		}
		l := strings.TrimSpace(string(line))
		if l == "" || strings.HasPrefix(l, "#") {
			continue
		}
		f := strings.Fields(l)
		if len(f) >= 2 && (strings.HasPrefix(f[1], "./") || strings.HasPrefix(f[1], "/")) {
			continue // ShellCrash also records local file providers in this list.
		}
		if len(f) < 2 || !nameRE.MatchString(f[0]) || (!strings.HasPrefix(f[1], "https://") && !strings.HasPrefix(f[1], "http://")) {
			fail("订阅名称或 URL 格式不受支持，保留原配置")
		}
		if _, dup := c.urls[f[0]]; dup {
			fail("订阅名重复")
		}
		c.names = append(c.names, f[0])
		c.urls[f[0]] = f[1]
	}
	return c
}

type diff struct {
	removed, managed map[string]bool
	added            []string
}

func providers(p *node, c catalog) (diff, bool) {
	if p == nil || p.Kind != yaml.MappingNode {
		fail("缺少 proxy-providers 映射")
	}
	d := diff{removed: map[string]bool{}, managed: map[string]bool{}}
	changed := false
	seen := map[string]bool{}
	var keep []*node
	for i := 0; i < len(p.Content); i += 2 {
		k, v := p.Content[i], p.Content[i+1]
		name := k.Value
		if seen[name] {
			fail("配置含重名来源")
		}
		seen[name] = true
		if val(v, "type") == "http" {
			d.managed[name] = true
			url, ok := c.urls[name]
			if !ok {
				d.removed[name] = true
				changed = true
				continue
			}
			if url != val(v, "url") {
				set(v, "url", str(url))
				changed = true
			}
		} else if _, clash := c.urls[name]; clash {
			fail("订阅名与本地来源重名 " + name)
		}
		keep = append(keep, k, v)
	}
	p.Content = keep
	var tmpl *node
	for _, name := range c.names {
		if seen[name] {
			continue
		}
		if tmpl == nil {
			tmpl = parse([]byte("type: http\ninterval: 43200\nhealth-check: {enable: true, lazy: true, url: 'https://www.gstatic.com/generate_204', interval: 180}\nheader: {User-Agent: [clash.meta]}\n"))
		}
		v := cloneNode(tmpl)
		set(v, "url", str(c.urls[name]))
		set(v, "path", str("./providers/wan2admin-"+name+".yaml"))
		p.Content = append(p.Content, str(name), v)
		d.added = append(d.added, name)
		changed = true
	}
	return d, changed
}
type syncRules struct {
	mainGroups    map[string]bool
	groupPrefixes map[string]string
}

func loadSyncRules(groups *node) syncRules {
	r := syncRules{
		mainGroups:    map[string]bool{},
		groupPrefixes: map[string]string{},
	}
	if env := strings.TrimSpace(os.Getenv("PROVIDER_SYNC_MAIN_GROUPS")); env != "" {
		for _, item := range strings.Split(env, ",") {
			if name := strings.TrimSpace(item); name != "" {
				r.mainGroups[name] = true
			}
		}
	} else if groups != nil && groups.Kind == yaml.SequenceNode {
		for _, g := range groups.Content {
			if val(g, "type") == "select" {
				if name := val(g, "name"); name != "" {
					r.mainGroups[name] = true
					break
				}
			}
		}
	}
	if env := strings.TrimSpace(os.Getenv("PROVIDER_SYNC_GROUP_PREFIXES")); env != "" {
		for _, item := range strings.Split(env, ",") {
			if eq := strings.IndexByte(item, '='); eq > 0 {
				g := strings.TrimSpace(item[:eq])
				p := strings.TrimSpace(item[eq+1:])
				if g != "" && p != "" {
					r.groupPrefixes[g] = p
				}
			}
		}
	}
	return r
}

func updateGroup(g *node, d diff, c catalog, sr syncRules) bool {
	changed := false
	gName := val(g, "name")
	for _, k := range []string{"use", "proxies"} {
		list := field(g, k)
		if list == nil {
			continue
		}
		if list.Kind != yaml.SequenceNode {
			fail("策略组列表格式异常")
		}
		hadManaged := false
		var keep []*node
		for _, item := range list.Content {
			if d.managed[item.Value] {
				hadManaged = true
			}
			if d.removed[item.Value] {
				changed = true
				continue
			}
			keep = append(keep, item)
		}
		if k == "proxies" && (hadManaged || sr.mainGroups[gName]) {
			for _, name := range d.added {
				keep = append(keep, str(name))
				changed = true
			}
		}
		if len(keep) == 0 && len(list.Content) > 0 {
			if k == "use" && val(g, "filter") != "" {
				prefix := sr.groupPrefixes[gName]
				for _, n := range c.names {
					if prefix == "" || (len(n) >= len(prefix) && strings.EqualFold(n[:len(prefix)], prefix)) {
						keep = append(keep, str(n))
					}
				}
			}
			if len(keep) == 0 {
				fail("移除后策略组将没有候选，请先调整 " + gName)
			}
		}
		list.Content = keep
	}
	return changed
}

// Encode only changed top-level sections. Preserve rules, DNS and credentials byte-for-byte.
func render(raw []byte, c catalog) ([]byte, diff, syncRules) {
	root := parse(raw)
	p := field(root, "proxy-providers")
	d, pc := providers(p, c)
	groups := field(root, "proxy-groups")
	if groups == nil || groups.Kind != yaml.SequenceNode {
		fail("缺少策略组")
	}
	sr := loadSyncRules(groups)
	gc := false
	kept := []*node{}
	names := map[string]bool{}
	for _, g := range groups.Content {
		name := val(g, "name")
		names[name] = true
		if _, managed := c.urls[name]; managed {
			use := field(g, "use")
			if use == nil || len(use.Content) != 1 || use.Content[0].Value != name {
				fail("订阅与策略组重名 " + name)
			}
		}
		if d.removed[name] {
			use := field(g, "use")
			if use == nil || len(use.Content) != 1 || use.Content[0].Value != name {
				fail("已删除来源与自定义组重名 " + name)
			}
			gc = true
			continue
		}
		if updateGroup(g, d, c, sr) {
			gc = true
		}
		kept = append(kept, g)
	}
	groups.Content = kept
	var tmpl *node
	for _, name := range c.names {
		if names[name] {
			continue
		}
		if tmpl == nil {
			tmpl = parse([]byte("{name: x, type: url-test, tolerance: 100, lazy: true, use: [x]}"))
		}
		g := cloneNode(tmpl)
		set(g, "name", str(name))
		field(g, "use").Content[0] = str(name)
		groups.Content = append(groups.Content, g)
		gc = true
	}
	if !pc && !gc {
		return raw, d, sr
	}
	lines := bytes.SplitAfter(raw, []byte("\n"))
	var buf bytes.Buffer
	buf.Grow(len(raw))
	cursor := 0
	for i := 0; i < len(root.Content); i += 2 {
		k := root.Content[i]
		if !(k.Value == "proxy-providers" && pc || k.Value == "proxy-groups" && gc) {
			continue
		}
		start := k.Line - 1
		end := len(lines)
		if i+2 < len(root.Content) {
			end = root.Content[i+2].Line - 1
		}
		if start < cursor {
			start = cursor
		}
		for _, l := range lines[cursor:start] {
			buf.Write(l)
		}
		part := &node{Kind: yaml.MappingNode, Content: []*node{str(k.Value), root.Content[i+1]}}
		buf.Write(encode(part))
		cursor = end
	}
	for _, l := range lines[cursor:] {
		buf.Write(l)
	}
	return buf.Bytes(), d, sr
}
func overlay(raw []byte, d diff, c catalog, sr syncRules) []byte {
	// ShellCrash uses trailing #group directives on flow-style entries.
	lines := bytes.SplitAfter(raw, []byte("\n"))
	changed := false
	for i, line := range lines {
		trimmed := bytes.TrimSpace(line)
		if len(trimmed) == 0 || trimmed[0] == '#' {
			continue
		}
		// Existing multiline overlays need no rewrite when all of their references survive.
		if !bytes.HasPrefix(trimmed, []byte("- {")) {
			root := parse(raw)
			if root.Kind != yaml.SequenceNode {
				fail("自定义策略组格式不受支持")
			}
			for _, g := range root.Content {
				if updateGroup(g, d, c, sr) || d.removed[val(g, "name")] {
					fail("请先调整多行自定义策略组 " + val(g, "name"))
				}
			}
			return raw
		}
		end := bytes.LastIndexByte(line, '}')
		if end < 0 {
			fail("自定义策略组不完整")
		}
		entry := parse(line[:end+1])
		if entry.Kind != yaml.SequenceNode || len(entry.Content) != 1 {
			fail("自定义策略组格式错误")
		}
		g := entry.Content[0]
		if d.removed[val(g, "name")] {
			fail("自定义策略组与已删除来源重名")
		}
		if updateGroup(g, d, c, sr) {
			enc := bytes.TrimSpace(encode(entry))
			out := make([]byte, 0, len(enc)+len(line)-end-1)
			out = append(out, enc...)
			out = append(out, line[end+1:]...)
			lines[i] = out
			changed = true
		}
	}
	if !changed {
		return raw
	}
	return bytes.Join(lines, nil)
}

type choice struct {
	Now string
}

func choices(raw []byte, live map[string]choice, d diff) []byte {
	var buf bytes.Buffer
	buf.Grow(len(raw))
	for len(raw) > 0 {
		var l []byte
		if nl := bytes.IndexByte(raw, '\n'); nl >= 0 {
			l, raw = raw[:nl+1], raw[nl+1:]
		} else {
			l, raw = raw, nil
		}
		trimmed := bytes.TrimRight(l, "\r\n")
		if comma := bytes.IndexByte(trimmed, ','); comma >= 0 {
			k := string(trimmed[:comma])
			v := string(trimmed[comma+1:])
			if d.removed[k] {
				continue
			}
			if d.removed[v] {
				cur := live[k].Now
				if cur == "" || d.removed[cur] {
					continue
				}
				buf.WriteString(k)
				buf.WriteByte(',')
				buf.WriteString(cur)
				buf.WriteByte('\n')
				continue
			}
		}
		buf.Write(l)
	}
	return buf.Bytes()
}

type providerReply struct{ VehicleType string }

func matches(c catalog, providerPath, groupsPath string) bool {
	var p struct{ Providers map[string]providerReply }
	var g struct{ Proxies map[string]choice }
	check(json.Unmarshal(read(providerPath), &p), "无法读取运行订阅")
	check(json.Unmarshal(read(groupsPath), &g), "无法读取运行策略组")
	n := 0
	for name, v := range p.Providers {
		if strings.EqualFold(v.VehicleType, "HTTP") {
			n++
			if _, ok := c.urls[name]; !ok {
				return false
			}
		}
	}
	for _, name := range c.names {
		if _, ok := g.Proxies[name]; !ok {
			return false
		}
	}
	return n == len(c.names)
}
func main() {
	defer func() {
		if e := recover(); e != nil {
			fmt.Fprintln(os.Stderr, e)
			os.Exit(1)
		}
	}()
	if len(os.Args) != 3 {
		fail("需要模式和暂存目录")
	}
	dir := os.Args[2]
	at := func(n string) string { return filepath.Join(dir, n) }
	c := sources(read(at("catalog")))
	if os.Args[1] == "verify" {
		if !matches(c, at("providers.json"), at("groups.json")) {
			os.Exit(2)
		}
		return
	}
	if os.Args[1] != "prepare" {
		fail("未知模式")
	}
	var live struct{ Proxies map[string]choice }
	check(json.Unmarshal(read(at("groups.json")), &live), "无法读取现有节点选择")
	base, bd, sr := render(read(at("base")), c)
	runtimeRaw := read(at("runtime"))
	run, rd, _ := render(runtimeRaw, c)
	for n := range rd.removed {
		bd.removed[n] = true
	}
	write(at("next-base"), base)
	write(at("next-runtime"), run)
	write(at("next-overlay"), overlay(read(at("overlay")), bd, c, sr))
	write(at("next-saved"), choices(read(at("saved")), live.Proxies, bd))
	type reloadBody struct {
		Payload string `json:"payload"`
	}
	payload, e := json.Marshal(reloadBody{string(run)})
	check(e, "无法创建热加载请求")
	write(at("reload.json"), payload)
	old, e := json.Marshal(reloadBody{string(runtimeRaw)})
	check(e, "无法创建回退请求")
	write(at("rollback.json"), old)
}

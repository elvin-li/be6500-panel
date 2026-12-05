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
	"sort"
	"strconv"
	"strings"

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
				return []byte(string(rune(r)))
			}
		}
		return m
	})
}

var nameRE = regexp.MustCompile("^[a-zA-Z0-9_-]{1,32}$")

func sources(b []byte) catalog {
	c := catalog{urls: map[string]string{}}
	for _, l := range strings.Split(string(b), "\n") {
		l = strings.TrimSpace(l)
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
	for _, name := range c.names {
		if seen[name] {
			continue
		}
		v := parse([]byte("type: http\ninterval: 43200\nhealth-check: {enable: true, lazy: true, url: 'https://www.gstatic.com/generate_204', interval: 180}\nheader: {User-Agent: [clash.meta]}\n"))
		set(v, "url", str(c.urls[name]))
		set(v, "path", str("./providers/wan2admin-"+name+".yaml"))
		p.Content = append(p.Content, str(name), v)
		d.added = append(d.added, name)
		changed = true
	}
	return d, changed
}
func updateGroup(g *node, d diff, c catalog) bool {
	changed := false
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
		if k == "proxies" && (hadManaged || val(g, "name") == "🚀 节点选择") {
			for _, name := range d.added {
				keep = append(keep, str(name))
				changed = true
			}
		}
		if len(keep) == 0 && len(list.Content) > 0 {
			if k == "use" && val(g, "filter") != "" {
				for _, n := range c.names {
					if val(g, "name") != "VIP-US" || strings.HasPrefix(strings.ToUpper(n), "VIP") {
						keep = append(keep, str(n))
					}
				}
			}
			if len(keep) == 0 {
				fail("移除后策略组将没有候选，请先调整 " + val(g, "name"))
			}
		}
		list.Content = keep
	}
	return changed
}

// Encode only changed top-level sections. Preserve rules, DNS and credentials byte-for-byte.
func render(raw []byte, c catalog) ([]byte, diff) {
	root := parse(raw)
	p := field(root, "proxy-providers")
	d, pc := providers(p, c)
	groups := field(root, "proxy-groups")
	if groups == nil || groups.Kind != yaml.SequenceNode {
		fail("缺少策略组")
	}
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
		if updateGroup(g, d, c) {
			gc = true
		}
		kept = append(kept, g)
	}
	groups.Content = kept
	for _, name := range c.names {
		if names[name] {
			continue
		}
		g := parse([]byte("{name: x, type: url-test, tolerance: 100, lazy: true, use: [x]}"))
		set(g, "name", str(name))
		field(g, "use").Content[0] = str(name)
		groups.Content = append(groups.Content, g)
		gc = true
	}
	type edit struct {
		start, end int
		data       string
	}
	var edits []edit
	lines := strings.SplitAfter(string(raw), "\n")
	for i := 0; i < len(root.Content); i += 2 {
		k := root.Content[i]
		if !(k.Value == "proxy-providers" && pc || k.Value == "proxy-groups" && gc) {
			continue
		}
		end := len(lines)
		if i+2 < len(root.Content) {
			end = root.Content[i+2].Line - 1
		}
		part := &node{Kind: yaml.MappingNode, Content: []*node{str(k.Value), root.Content[i+1]}}
		edits = append(edits, edit{k.Line - 1, end, string(encode(part))})
	}
	sort.Slice(edits, func(i, j int) bool { return edits[i].start > edits[j].start })
	for _, e := range edits {
		lines = append(lines[:e.start], append([]string{e.data}, lines[e.end:]...)...)
	}
	return []byte(strings.Join(lines, "")), d
}
func overlay(raw []byte, d diff, c catalog) []byte {
	// ShellCrash uses trailing #group directives on flow-style entries.
	lines := strings.SplitAfter(string(raw), "\n")
	for i, line := range lines {
		if strings.HasPrefix(strings.TrimSpace(line), "#") || strings.TrimSpace(line) == "" {
			continue
		}
		// Existing multiline overlays need no rewrite when all of their references survive.
		if !strings.HasPrefix(strings.TrimSpace(line), "- {") {
			root := parse(raw)
			if root.Kind != yaml.SequenceNode {
				fail("自定义策略组格式不受支持")
			}
			for _, g := range root.Content {
				if updateGroup(g, d, c) || d.removed[val(g, "name")] {
					fail("请先调整多行自定义策略组 " + val(g, "name"))
				}
			}
			return raw
		}
		end := strings.LastIndex(line, "}")
		if end < 0 {
			fail("自定义策略组不完整")
		}
		entry := parse([]byte(line[:end+1]))
		if entry.Kind != yaml.SequenceNode || len(entry.Content) != 1 {
			fail("自定义策略组格式错误")
		}
		g := entry.Content[0]
		if d.removed[val(g, "name")] {
			fail("自定义策略组与已删除来源重名")
		}
		if updateGroup(g, d, c) {
			lines[i] = strings.TrimSpace(string(encode(entry))) + line[end+1:]
		}
	}
	return []byte(strings.Join(lines, ""))
}

type choice struct {
	Now string
	All []string
}

func choices(raw []byte, live map[string]choice, d diff) []byte {
	var out []string
	for _, l := range strings.SplitAfter(string(raw), "\n") {
		pair := strings.SplitN(strings.TrimRight(l, "\r\n"), ",", 2)
		if len(pair) == 2 {
			if d.removed[pair[0]] {
				continue
			}
			if d.removed[pair[1]] {
				cur := live[pair[0]].Now
				if cur == "" || d.removed[cur] {
					continue
				}
				l = pair[0] + "," + cur + "\n"
			}
		}
		out = append(out, l)
	}
	return []byte(strings.Join(out, ""))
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
	base, bd := render(read(at("base")), c)
	run, rd := render(read(at("runtime")), c)
	for n := range rd.removed {
		bd.removed[n] = true
	}
	write(at("next-base"), base)
	write(at("next-runtime"), run)
	write(at("next-overlay"), overlay(read(at("overlay")), bd, c))
	write(at("next-saved"), choices(read(at("saved")), live.Proxies, bd))
	payload, e := json.Marshal(map[string]string{"payload": string(run)})
	check(e, "无法创建热加载请求")
	write(at("reload.json"), payload)
	old, e := json.Marshal(map[string]string{"payload": string(read(at("runtime")))})
	check(e, "无法创建回退请求")
	write(at("rollback.json"), old)
}

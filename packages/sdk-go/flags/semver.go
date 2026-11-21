package flags

import (
	"regexp"
	"strings"
)

// Semver is a parsed strict SemVer 2.0 version: the three core ids and the pre-release ids (build metadata is
// ignored). Numeric ids compare by (length, digits), exact at any size.
type Semver struct{ Core, Pre []string }

var (
	numRE    = regexp.MustCompile(`^(0|[1-9][0-9]*)$`)
	digitsRE = regexp.MustCompile(`^[0-9]+$`)
	idRE     = regexp.MustCompile(`^[0-9A-Za-z-]+$`)
)

func all(ids []string, ok func(string) bool) bool {
	for _, id := range ids {
		if !ok(id) {
			return false
		}
	}
	return true
}

// ParseSemver parses strict SemVer 2.0: no "v" prefix, three numeric parts, no leading zeros.
func ParseSemver(s string) (Semver, bool) {
	main, build, hasBuild := strings.Cut(s, "+")
	if hasBuild && !all(strings.Split(build, "."), idRE.MatchString) {
		return Semver{}, false
	}
	core, pre, hasPre := strings.Cut(main, "-")
	c := strings.Split(core, ".")
	if len(c) != 3 || !all(c, numRE.MatchString) {
		return Semver{}, false
	}
	var p []string
	if hasPre {
		p = strings.Split(pre, ".")
		if !all(p, func(id string) bool {
			return idRE.MatchString(id) && (!digitsRE.MatchString(id) || numRE.MatchString(id))
		}) {
			return Semver{}, false
		}
	}
	return Semver{c, p}, true
}

func cmpStr(a, b string) int { return strings.Compare(a, b) }

func cmpNum(a, b string) int {
	if len(a) != len(b) {
		return len(a) - len(b)
	}
	return cmpStr(a, b)
}

// CompareSemver orders two versions by SemVer precedence: negative, zero or positive.
func CompareSemver(a, b Semver) int {
	for i := 0; i < 3; i++ {
		if c := cmpNum(a.Core[i], b.Core[i]); c != 0 {
			return c
		}
	}
	// a release ranks above any of its pre-releases
	if len(a.Pre) == 0 || len(b.Pre) == 0 {
		return len(b.Pre) - len(a.Pre)
	}
	for i := 0; i < len(a.Pre) && i < len(b.Pre); i++ {
		na, nb := digitsRE.MatchString(a.Pre[i]), digitsRE.MatchString(b.Pre[i])
		var c int
		switch {
		case na && nb:
			c = cmpNum(a.Pre[i], b.Pre[i])
		case na:
			c = -1
		case nb:
			c = 1
		default:
			c = cmpStr(a.Pre[i], b.Pre[i])
		}
		if c != 0 {
			return c
		}
	}
	return len(a.Pre) - len(b.Pre)
}

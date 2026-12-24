package main

import (
	"cmp"
	"slices"
)

type uidRadioActivity struct {
	UID      int      `json:"uid"`
	Packages []string `json:"packages"`
	Seconds  float64  `json:"radio_active_s"`
	Count    int64    `json:"count"`
	Percent  *float64 `json:"radio_active_percent"`
}

func (a *radioAttribution) setUIDRadioActivity(stats batteryCheckin, deviceActiveS *float64) {
	a.RadioActiveByUID = []uidRadioActivity{}
	var ranked []int
	for uid, charge := range stats.mobileRadioByUID {
		if charge.microseconds > 0 || charge.count > 0 {
			ranked = append(ranked, uid)
		}
		if stats.uid > 0 && uid == stats.uid {
			seconds := float64(charge.microseconds) / 1e6
			a.LanternRadioActiveS = &seconds
			a.LanternRadioActivePercent = uidRadioActivePercent(seconds, deviceActiveS)
		}
	}
	slices.SortFunc(ranked, func(i, j int) int {
		return cmp.Or(cmp.Compare(stats.mobileRadioByUID[j].microseconds, stats.mobileRadioByUID[i].microseconds), cmp.Compare(i, j))
	})
	for _, uid := range ranked[:min(len(ranked), 8)] {
		charge := stats.mobileRadioByUID[uid]
		packages := append([]string{}, stats.packagesByUID[uid]...)
		slices.Sort(packages)
		packages = slices.Compact(packages)
		seconds := float64(charge.microseconds) / 1e6
		a.RadioActiveByUID = append(a.RadioActiveByUID, uidRadioActivity{
			UID: uid, Packages: packages[:min(len(packages), 3)], Seconds: seconds,
			Count: charge.count, Percent: uidRadioActivePercent(seconds, deviceActiveS),
		})
	}
}

func uidRadioActivePercent(seconds float64, deviceActiveS *float64) *float64 {
	if deviceActiveS == nil || *deviceActiveS <= 0 {
		return nil
	}
	return new(100 * seconds / *deviceActiveS)
}

package main

import (
	"maps"

	"go.temporal.io/server/common/dynamicconfig"
)

// 권한 검사를 비껴가게 하는 키. 재시작 없이 바뀌어 시작 검사로는 막지 못함
var pinnedKeys = []dynamicconfig.Key{
	dynamicconfig.DisableStreamingAuthorizer.Key(),
	dynamicconfig.EnableCrossNamespaceCommands.Key(),
	dynamicconfig.EnableTokenNamespaceEnforcement.Key(),
	dynamicconfig.ExposeAuthorizerErrors.Key(),
}

type notifyingClient interface {
	dynamicconfig.Client
	dynamicconfig.NotifyingClient
}

// pinnedClient는 파일에 무엇이 있든 pinnedKeys를 없는 값으로 돌려주어 서버의 기본값을 쓰게 한다.
type pinnedClient struct {
	file notifyingClient
}

var _ notifyingClient = pinnedClient{}

func (c pinnedClient) GetValue(key dynamicconfig.Key) []dynamicconfig.ConstrainedValue {
	for _, pinned := range pinnedKeys {
		if key == pinned {
			return nil
		}
	}
	return c.file.GetValue(key)
}

func (c pinnedClient) Subscribe(update dynamicconfig.ClientUpdateFunc) (cancel func()) {
	return c.file.Subscribe(func(changed map[dynamicconfig.Key][]dynamicconfig.ConstrainedValue) {
		// 다른 구독자와 함께 쓰는 맵이라 사본에서 지움
		changed = maps.Clone(changed)
		for _, pinned := range pinnedKeys {
			delete(changed, pinned)
		}
		update(changed)
	})
}

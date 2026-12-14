import { NavigationContext } from '@react-navigation/native';
import { useContext, useEffect, useState } from 'react';
import { StatusBar, type StatusBarStyle } from 'react-native';

/**
 * 焦点感知状态栏：仅在所属导航屏处于焦点态时挂载到 RN StatusBar 栈顶并同步原生样式。
 *
 * `RootNavigator` 开启了 `freezeOnBlur: true`，页面被压栈瞬间由 `react-freeze` 挂起；
 * 若只靠静态挂载的 `<StatusBar>`，压栈与退栈解冻期间可能因状态合并跳过样式重推（如浅色评论页退回深色播放页后仍滞留黑字）。
 * 此处用 `focusRevision` 在每次 `focus` 事件强制递增 key 重入栈顶，导航树外（兜底页 / 单测）无 Context 时恒视为焦点态。
 */
export function FocusedStatusBar({ barStyle }: { barStyle: StatusBarStyle }) {
    const navigation = useContext(NavigationContext);
    const [isFocused, setIsFocused] = useState(() =>
        navigation ? navigation.isFocused() : true,
    );
    const [focusRevision, setFocusRevision] = useState(0);

    useEffect(() => {
        if (!navigation) {
            setIsFocused(true);
            return;
        }
        setIsFocused(navigation.isFocused());
        const unsubFocus = navigation.addListener('focus', () => {
            setIsFocused(true);
            setFocusRevision(rev => rev + 1);
        });
        const unsubBlur = navigation.addListener('blur', () => {
            setIsFocused(false);
        });
        return () => {
            unsubFocus();
            unsubBlur();
        };
    }, [navigation]);

    useEffect(() => {
        if (isFocused && typeof StatusBar.setBarStyle === 'function') {
            StatusBar.setBarStyle(barStyle, true);
        }
    }, [isFocused, focusRevision, barStyle]);

    return isFocused ? (
        <StatusBar key={focusRevision} barStyle={barStyle} animated />
    ) : null;
}

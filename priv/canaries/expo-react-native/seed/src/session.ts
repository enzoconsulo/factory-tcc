import AsyncStorage from '@react-native-async-storage/async-storage';

const KEY = 'fixit-token';

export const getToken = () => AsyncStorage.getItem(KEY);
export const setToken = (token: string) => AsyncStorage.setItem(KEY, token);
export const clearToken = () => AsyncStorage.removeItem(KEY);

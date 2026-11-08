import { Pressable, StyleSheet, Text } from 'react-native';

export type Row = { id: string; title: string; bike: string; status: string };

export function RequestRow({ item, onPress }: { item: Row; onPress: () => void }) {
  return (
    <Pressable onPress={onPress} style={styles.row}>
      <Text style={styles.title}>{item.title}</Text>
      <Text style={styles.sub}>
        {item.bike} - {item.status}
      </Text>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  row: { backgroundColor: '#ffffff', padding: 16, borderRadius: 12, marginBottom: 8 },
  title: { fontSize: 17, fontWeight: '600', color: '#1f2933' },
  sub: { fontSize: 14, color: '#697586', marginTop: 4 },
});
